defmodule OpsCenter.Xmpp.Session do
  @moduledoc """
  A single XMPP client-to-server connection — epic B-513, WA (B-531) + WB (B-532).

  A `:gen_statem` that owns one TCP/TLS socket and drives the c2s handshake:

      connect → open stream → STARTTLS → (secure) reopen stream → SASL PLAIN
              → (auth) reopen stream → resource bind → enable SM → presence → established

  Inbound bytes are fed to a per-connection `OpsCenter.Xmpp.Parser`; each completed
  stanza is either consumed by the handshake or, once `:established`, handed to
  the host's `OpsCenter.Xmpp.Handler`. Outbound stanzas are built by `OpsCenter.Xmpp.Stanza`.

  ## Stream management + resume (WB / B-532)

  After bind the session negotiates **XEP-0198 Stream Management** (`<enable
  resume='true'/>`), then tracks acks via `OpsCenter.Xmpp.SM`: it answers the server's
  `<r/>` with `<a h=…/>`, requests acks for its own sends, and buffers unacked
  stanzas. When the TCP link drops — the common case being a **HAProxy reload**
  disturbing the long-lived connection — the session does **not** die: it
  reconnects with bounded exponential backoff and, if the server granted a resume
  id, sends `<resume/>` to pick up the *same* stream (presence intact, unacked
  stanzas replayed). If resumption is refused (`<failed/>`) or SM was never
  granted, it falls back to a clean fresh bind + re-presence. This is the
  difference between an agent blinking offline on every reload and staying present.

  ## Request/reply (`ask`) is WC (B-533), layered above `handle_stanza`.

  ## Options (`start_link/1`)

    * `:jid` (required)      — bare JID string, `local@domain`
    * `:password` (required) — SASL password
    * `:host` / `:port`      — default: JID domain / 5222
    * `:tls`                 — `:starttls` (default) | `:direct` | `:none`
    * `:stream_management`   — negotiate SM after bind (default `true`)
    * `:handler`             — module implementing `OpsCenter.Xmpp.Handler`
    * `:handler_context`     — opaque term passed to the handler
    * `:presence`            — initial presence opts (see `OpsCenter.Xmpp.Stanza.presence/1`)
    * `:rooms`               — `[{room_jid, nick}]` to auto-join once established
    * `:name`                — optional `:gen_statem` registered name
  """

  @behaviour :gen_statem

  alias OpsCenter.Xmpp.JID
  alias OpsCenter.Xmpp.Parser
  alias OpsCenter.Xmpp.SM
  alias OpsCenter.Xmpp.Stanza

  require Logger

  # Reconnect backoff (WB): jittered exponential, base 1s, capped at 30s.
  @backoff_base_ms 1_000
  @backoff_cap_ms 30_000

  defstruct [
    :cfg,
    :socket,
    :transport,
    :parser,
    :jid,
    :bound_jid,
    :handler,
    :handler_ctx,
    :sm,
    tls_active: false,
    authed: false,
    want_sm: true,
    resuming: false,
    reconnect_attempt: 0,
    iq_counter: 0
  ]

  # --- Public API ------------------------------------------------------------

  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) do
    case Keyword.get(opts, :name) do
      nil -> :gen_statem.start_link(__MODULE__, opts, [])
      name -> :gen_statem.start_link({:local, name}, __MODULE__, opts, [])
    end
  end

  @doc """
  Child spec so a host can drop a session into its supervision tree (WD / B-534).
  `:transient` — a clean stop (`:normal`) stays down, an abnormal crash restarts.
  Transient TCP drops are now handled *in-process* (reconnect + SM resume, WB), so
  the supervisor only restarts on a genuine handshake/protocol failure.
  """
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :transient
    }
  end

  @doc "Send raw stanza iodata now (fire-and-forget)."
  @spec send_stanza(:gen_statem.server_ref(), iodata()) :: :ok
  def send_stanza(ref, iodata), do: :gen_statem.cast(ref, {:send, iodata})

  @doc "The bound full JID once established, else `nil`."
  @spec bound_jid(:gen_statem.server_ref()) :: String.t() | nil
  def bound_jid(ref), do: :gen_statem.call(ref, :bound_jid)

  # --- gen_statem callbacks --------------------------------------------------

  @impl true
  def callback_mode, do: :handle_event_function

  @impl true
  def init(opts) do
    jid = JID.parse!(Keyword.fetch!(opts, :jid))

    cfg = %{
      jid: jid,
      password: Keyword.fetch!(opts, :password),
      host: opts |> Keyword.get(:host, jid.domain) |> to_charlist(),
      port: Keyword.get(opts, :port, 5222),
      tls: Keyword.get(opts, :tls, :starttls),
      presence: Keyword.get(opts, :presence, []),
      rooms: Keyword.get(opts, :rooms, [])
    }

    data = %__MODULE__{
      cfg: cfg,
      parser: Parser.new(),
      jid: jid,
      sm: SM.new(),
      want_sm: Keyword.get(opts, :stream_management, true),
      handler: Keyword.get(opts, :handler),
      handler_ctx: Keyword.get(opts, :handler_context)
    }

    {:ok, :connecting, data, {:next_event, :internal, :connect}}
  end

  @impl true
  # Open the socket + send the opening stream header. On failure, back off and
  # retry rather than dying — the bus may be briefly unreachable at boot.
  def handle_event(:internal, :connect, :connecting, data) do
    case open_socket(data) do
      {:ok, data} -> {:keep_state, data}
      {:error, reason} -> reconnect(data, {:connect_failed, reason})
    end
  end

  # Backoff elapsed: try to re-open the socket. A successful open resumes the
  # handshake in :connecting (the `resuming` flag routes it to `<resume/>` vs bind).
  def handle_event(:state_timeout, :retry, :reconnecting, data) do
    case open_socket(data) do
      {:ok, data} -> {:next_state, :connecting, data}
      {:error, reason} -> reconnect(data, {:reconnect_failed, reason})
    end
  end

  # Inbound bytes from either transport.
  def handle_event(:info, {trans, socket, bin}, state, data) when trans in [:tcp, :ssl] and socket == data.socket do
    case Parser.parse(data.parser, bin) do
      {:ok, parser, events} ->
        data = %{data | parser: parser}
        result = Enum.reduce_while(events, {:keep, state, data}, &step/2)
        # NB: rearm is done per-outcome in finalize_reduce, NOT here — re-arming
        # `active:once` before a TLS upgrade would race `:ssl.connect` taking over
        # the socket. After a chunk is consumed the socket is passive (its `once`
        # budget spent), which is exactly what `:ssl.connect` needs at STARTTLS.
        finalize_reduce(result)

      {:error, reason} ->
        {:stop, {:parse_error, reason}}
    end
  end

  # Transport closed / errored on the *current* socket: reconnect (WB), don't die.
  def handle_event(:info, {closed, socket}, _state, data)
      when closed in [:tcp_closed, :ssl_closed] and socket == data.socket do
    handle_drop(:closed, data)
  end

  def handle_event(:info, {err, socket, reason}, _state, data)
      when err in [:tcp_error, :ssl_error] and socket == data.socket do
    handle_drop({:transport_error, reason}, data)
  end

  # Outbound send once established → buffer for SM first (so a failed write still
  # replays on resume), then write. A write failure means the link just died mid-
  # send (the classic HAProxy-reload race): reconnect + resume rather than crash.
  def handle_event(:cast, {:send, iodata}, :established, data) do
    data = %{data | sm: SM.track_outbound(data.sm, iodata)}

    case write(data, iodata) do
      :ok ->
        if SM.enabled?(data.sm), do: emit(data, Stanza.sm_request())
        {:keep_state, data}

      {:error, reason} ->
        handle_drop({:send_failed, reason}, data)
    end
  end

  # Outbound send while (re)connecting: if SM is on we buffer it so it replays on
  # resume; otherwise, with no socket, it is dropped (logged). With a live socket
  # mid-handshake we just write it (WA behaviour).
  def handle_event(:cast, {:send, iodata}, _state, data) do
    cond do
      is_nil(data.socket) and SM.enabled?(data.sm) ->
        {:keep_state, %{data | sm: SM.track_outbound(data.sm, iodata)}}

      is_nil(data.socket) ->
        Logger.warning("OpsCenter.Xmpp: dropping outbound stanza — no connection and SM not active")
        {:keep_state, data}

      true ->
        emit(data, iodata)
        {:keep_state, data}
    end
  end

  def handle_event({:call, from}, :bound_jid, _state, data) do
    {:keep_state, data, [{:reply, from, data.bound_jid}]}
  end

  def handle_event(_type, _content, _state, data), do: {:keep_state, data}

  @impl true
  def terminate(_reason, _state, data) do
    if data.socket, do: close(data)
    :ok
  end

  # --- Handshake step reducer ------------------------------------------------
  #
  # Each parser event advances the handshake. `step/2` folds over the events in a
  # chunk; a control transition (TLS upgrade, stream restart) halts the fold and
  # is carried out synchronously, since the server sends those as their own write.

  # Ignore the stream header + end markers at the fold level.
  defp step({:stream_start, _name, _attrs}, {_, state, data}), do: {:cont, {:keep, state, data}}
  defp step(:stream_end, {_, _state, data}), do: {:halt, {:stop, :normal, data}}

  defp step({:stanza, stanza}, {_, state, data}) do
    case handle_stanza(stanza, state, data) do
      {:keep, data} -> {:cont, {:keep, state, data}}
      {:goto, next, data} -> {:cont, {:keep, next, data}}
      {:upgrade_tls, data} -> {:halt, {:upgrade_tls, data}}
      {:restart_stream, data} -> {:halt, {:restart_stream, data}}
      {:stop, reason, data} -> {:halt, {:stop, reason, data}}
    end
  end

  # Translate the fold outcome into a gen_statem return.
  defp finalize_reduce({:keep, state, data}) do
    rearm(data)
    {:next_state, state, data}
  end

  defp finalize_reduce({:stop, reason, data}), do: stop_with(reason, data)

  defp finalize_reduce({:upgrade_tls, data}) do
    case :ssl.connect(data.socket, ssl_opts(data.cfg.host), 15_000) do
      {:ok, tls_socket} ->
        data = %{data | socket: tls_socket, transport: :ssl, tls_active: true, parser: Parser.new()}
        emit(data, Stanza.stream_header(data.jid.domain))
        rearm(data)
        {:next_state, :connecting, data}

      {:error, reason} ->
        {:stop, {:tls_failed, reason}}
    end
  end

  defp finalize_reduce({:restart_stream, data}) do
    data = %{data | parser: Parser.new()}
    emit(data, Stanza.stream_header(data.jid.domain))
    rearm(data)
    {:next_state, :connecting, data}
  end

  defp stop_with(:normal, data) do
    notify_disconnected(data, :normal)
    {:stop, :normal}
  end

  defp stop_with(reason, data) do
    notify_disconnected(data, reason)
    {:stop, reason}
  end

  # --- Per-stanza handshake logic --------------------------------------------

  # <stream:features>: decide the next handshake step from where we are.
  defp handle_stanza({"stream:features", _attrs, children}, _state, data) do
    cond do
      not data.tls_active and data.cfg.tls == :starttls and has_child?(children, "starttls") ->
        emit(data, Stanza.starttls())
        {:goto, :starttls_wait, data}

      not data.authed ->
        emit(data, Stanza.sasl_plain(data.jid.local, data.cfg.password))
        {:goto, :auth_wait, data}

      data.resuming and SM.resumable?(data.sm) ->
        # WB: resume the previous stream instead of a fresh bind.
        emit(data, Stanza.sm_resume(SM.resume_id(data.sm), SM.in_h(data.sm)))
        {:goto, :resume_wait, data}

      true ->
        {id, data} = next_id(data)
        emit(data, Stanza.bind_iq(id))
        {:goto, :bind_wait, data}
    end
  end

  # STARTTLS <proceed/> — upgrade the socket.
  defp handle_stanza({"proceed", _attrs, _children}, :starttls_wait, data), do: {:upgrade_tls, data}

  defp handle_stanza({"failure", _attrs, _children}, :starttls_wait, data), do: {:stop, :starttls_failed, data}

  # SASL result.
  defp handle_stanza({"success", _attrs, _children}, :auth_wait, data), do: {:restart_stream, %{data | authed: true}}

  defp handle_stanza({"failure", _attrs, _children}, :auth_wait, data), do: {:stop, :auth_failed, data}

  # Resource-bind result: extract the full JID, then enable SM (WB) or go straight
  # to established when SM is disabled.
  defp handle_stanza({"iq", attrs, children} = stanza, :bind_wait, data) do
    if Map.get(attrs, "type") == "result" do
      bound = extract_bound_jid(children) || JID.bare(data.jid)
      data = %{data | bound_jid: bound}

      if data.want_sm do
        emit(data, Stanza.sm_enable())
        {:goto, :sm_enabling, data}
      else
        go_established(data)
      end
    else
      # Not the bind result we expected; surface it and keep waiting.
      deliver(stanza, data)
      {:keep, data}
    end
  end

  # SM negotiation result (WB).
  defp handle_stanza({"enabled", attrs, _children}, :sm_enabling, data) do
    resume_id = if Map.get(attrs, "resume") in ["true", "1"], do: Map.get(attrs, "id")
    go_established(%{data | sm: SM.enable(data.sm, resume_id)})
  end

  defp handle_stanza({"failed", _attrs, _children}, :sm_enabling, data) do
    Logger.info("OpsCenter.Xmpp: server rejected SM enable; continuing without stream management")
    go_established(data)
  end

  # Resume result (WB).
  defp handle_stanza({"resumed", attrs, _children}, :resume_wait, data) do
    Logger.info("OpsCenter.Xmpp: SM stream resumed for #{data.bound_jid}")
    enter_resumed(attrs, data)
  end

  defp handle_stanza({"failed", _attrs, _children}, :resume_wait, data) do
    Logger.info("OpsCenter.Xmpp: SM resume refused; falling back to a fresh bind")
    if data.bound_jid, do: notify_disconnected(data, :resume_failed)
    data = %{data | sm: SM.new(), bound_jid: nil, resuming: false}
    {id, data} = next_id(data)
    emit(data, Stanza.bind_iq(id))
    {:goto, :bind_wait, data}
  end

  # Established: SM control nonzas first, then counted stanzas → the host handler.
  defp handle_stanza({"r", _attrs, _children}, :established, data) do
    emit(data, Stanza.sm_ack(SM.in_h(data.sm)))
    {:keep, data}
  end

  defp handle_stanza({"a", attrs, _children}, :established, data) do
    {:keep, %{data | sm: ack_from(data.sm, attrs)}}
  end

  defp handle_stanza({name, _attrs, _children} = stanza, :established, data) when name in ["message", "presence", "iq"] do
    data = %{data | sm: SM.note_inbound(data.sm)}
    deliver(stanza, data)
    {:keep, data}
  end

  defp handle_stanza(stanza, :established, data) do
    deliver(stanza, data)
    {:keep, data}
  end

  # Anything else mid-handshake: ignore quietly.
  defp handle_stanza(_stanza, _state, data), do: {:keep, data}

  # Fresh establishment (initial connect or cold reconnect): announce presence,
  # join rooms, notify the handler. Counted through SM so the h stays in sync.
  defp go_established(data) do
    data = track_and_send(data, Stanza.presence(data.cfg.presence))

    data =
      Enum.reduce(data.cfg.rooms, data, fn {room, nick}, d ->
        track_and_send(d, Stanza.muc_join(room, nick))
      end)

    maybe_handle_connected(data)
    {:goto, :established, %{data | resuming: false, reconnect_attempt: 0}}
  end

  # Seamless re-establishment via SM resume: the stream (and presence) survived,
  # so we do NOT re-announce presence or re-notify the handler — we just trim what
  # the server acked and replay whatever it still hasn't seen.
  defp enter_resumed(attrs, data) do
    data = %{data | sm: ack_from(data.sm, attrs)}

    case SM.pending(data.sm) do
      [] ->
        :ok

      pending ->
        Enum.each(pending, &emit(data, &1))
        emit(data, Stanza.sm_request())
    end

    {:goto, :established, %{data | resuming: false, reconnect_attempt: 0}}
  end

  # --- Reconnect / drop handling (WB) ----------------------------------------

  # A live socket dropped. Resume if we can (seamless, presence preserved); else
  # tell the handler we're down and schedule a cold reconnect (fresh bind).
  defp handle_drop(reason, data) do
    if SM.resumable?(data.sm) do
      Logger.info("OpsCenter.Xmpp: link dropped (#{inspect(reason)}); will attempt SM resume")
      reconnect(%{data | resuming: true}, reason)
    else
      if data.bound_jid, do: notify_disconnected(data, reason)
      reconnect(%{data | resuming: false, sm: SM.new(), bound_jid: nil}, reason)
    end
  end

  defp reconnect(data, reason) do
    attempt = data.reconnect_attempt + 1
    ms = backoff_ms(attempt)
    Logger.warning("OpsCenter.Xmpp: reconnecting in #{ms}ms (attempt #{attempt}) after #{inspect(reason)}")

    {:next_state, :reconnecting, %{data | socket: nil, reconnect_attempt: attempt}, [{:state_timeout, ms, :retry}]}
  end

  # Jittered exponential backoff, capped. Exponent clamped so we never build a
  # needless bignum before the cap applies.
  defp backoff_ms(attempt) do
    exp = min(attempt - 1, 16)
    ceil = min(@backoff_cap_ms, @backoff_base_ms * Integer.pow(2, exp))
    half = div(ceil, 2)
    half + :rand.uniform(half + 1)
  end

  defp open_socket(data) do
    %{host: host, port: port, tls: tls} = data.cfg

    result =
      if tls == :direct do
        :ssl.connect(host, port, ssl_opts(host), 15_000)
      else
        :gen_tcp.connect(host, port, [:binary, active: :once, packet: :raw], 15_000)
      end

    case result do
      {:ok, socket} ->
        transport = if tls == :direct, do: :ssl, else: :gen_tcp

        data = %{
          data
          | socket: socket,
            transport: transport,
            tls_active: tls == :direct,
            authed: false,
            parser: Parser.new()
        }

        emit(data, Stanza.stream_header(data.jid.domain))
        {:ok, data}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ack_from(sm, attrs) do
    case Integer.parse(Map.get(attrs, "h", "")) do
      {h, _} -> SM.ack(sm, h)
      :error -> sm
    end
  end

  # Send a countable stanza: buffer + count it for SM, write it, then request an
  # ack so the server confirms receipt (and our buffer can trim). Writes are
  # best-effort — a failure here (socket dying) leaves the stanza buffered and the
  # follow-on close event drives reconnect + replay. SM-disabled ⇒ a plain write.
  defp track_and_send(data, iodata) do
    sm = SM.track_outbound(data.sm, iodata)
    emit(data, iodata)
    if SM.enabled?(sm), do: emit(data, Stanza.sm_request())
    %{data | sm: sm}
  end

  # --- Handler dispatch ------------------------------------------------------

  defp maybe_handle_connected(%{handler: handler} = data) when is_atom(handler) and not is_nil(handler) do
    if function_exported?(handler, :handle_connected, 2) do
      handler.handle_connected(data.bound_jid, data.handler_ctx)
    end
  end

  defp maybe_handle_connected(_data), do: :ok

  # A reply that resolves a pending `ask/4` waiter (WC / B-533) is consumed here —
  # `OpsCenter.Xmpp.Waiters` sends it to the blocked caller and we do NOT forward it to
  # the host handler. Everything else (and every non-`message` stanza) falls
  # through to the handler unchanged.
  defp deliver(stanza, data) do
    if consumed_by_waiter?(stanza) do
      :ok
    else
      dispatch(stanza, data)
    end
  end

  defp consumed_by_waiter?({"message", _attrs, _children} = stanza) do
    OpsCenter.Xmpp.Waiters.try_deliver(stanza) == :consumed
  end

  defp consumed_by_waiter?(_stanza), do: false

  defp dispatch(stanza, %{handler: handler} = data) when is_atom(handler) and not is_nil(handler) do
    handler.handle_stanza(stanza, data.handler_ctx)
  rescue
    e -> Logger.warning("OpsCenter.Xmpp handler crashed on stanza: #{inspect(e)}")
  end

  defp dispatch(_stanza, _data), do: :ok

  defp notify_disconnected(%{handler: handler} = data, reason) when is_atom(handler) and not is_nil(handler) do
    if function_exported?(handler, :handle_disconnected, 2) do
      handler.handle_disconnected(reason, data.handler_ctx)
    end
  end

  defp notify_disconnected(_data, _reason), do: :ok

  # --- Transport helpers -----------------------------------------------------

  defp write(%{transport: :ssl, socket: s}, iodata), do: :ssl.send(s, iodata)
  defp write(%{transport: :gen_tcp, socket: s}, iodata), do: :gen_tcp.send(s, iodata)

  # Best-effort write: never crashes on a dead socket. A failure is logged at
  # debug (the follow-on `{:ssl_closed}`/`{:ssl_error}` event drives reconnect).
  defp emit(data, iodata) do
    case write(data, iodata) do
      :ok -> :ok
      {:error, reason} -> Logger.debug("OpsCenter.Xmpp: write failed (#{inspect(reason)}); link likely dropped")
    end

    :ok
  end

  defp rearm(%{transport: :ssl, socket: s}), do: :ssl.setopts(s, active: :once)
  defp rearm(%{transport: :gen_tcp, socket: s}), do: :inet.setopts(s, active: :once)

  defp close(%{transport: :ssl, socket: s}), do: :ssl.close(s)
  defp close(%{transport: :gen_tcp, socket: s}), do: :gen_tcp.close(s)

  defp ssl_opts(host) do
    [
      :binary,
      active: :once,
      packet: :raw,
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: host,
      depth: 3
    ]
  end

  # --- Small helpers ---------------------------------------------------------

  defp next_id(data) do
    n = data.iq_counter + 1
    {"iq-#{n}", %{data | iq_counter: n}}
  end

  defp has_child?(children, name) do
    Enum.any?(children, fn
      {n, _a, _c} -> strip_ns(n) == name
      _ -> false
    end)
  end

  defp extract_bound_jid(children) do
    with {_, _, bind_children} <- Enum.find(children, &match_local(&1, "bind")),
         {_, _, jid_children} <- Enum.find(bind_children, &match_local(&1, "jid")),
         [text | _] <- jid_children,
         true <- is_binary(text) do
      text
    else
      _ -> nil
    end
  end

  defp match_local({n, _a, _c}, name), do: strip_ns(n) == name
  defp match_local(_, _), do: false

  defp strip_ns(name) do
    case String.split(name, ":", parts: 2) do
      [_prefix, local] -> local
      [local] -> local
    end
  end
end
