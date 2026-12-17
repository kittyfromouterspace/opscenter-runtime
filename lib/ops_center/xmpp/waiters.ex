defmodule OpsCenter.Xmpp.Waiters do
  @moduledoc """
  Correlation registry for in-flight `OpsCenter.Xmpp.Client.ask/4` questions — epic
  B-513, WC (B-533).

  This is the seam that lets a reply reach the **caller that is blocked in its own
  process** (the isolation contract, doc §5.3). It is a shared lookup — a named,
  public ETS table — used from two sides:

    * **`ask/4` (in the caller's process)** calls `register/2` before it blocks in a
      `receive`, mapping its correlation token → its own pid.
    * **the session (in the session's process)** calls `try_deliver/1` for each
      inbound `<message>`; if the message's correlation token (`OpsCenter.Xmpp.Reply`)
      hits a registered waiter, `resolve/2` does `send(caller, {:xmpp_reply, token,
      text})` to unblock it, and the stanza is **consumed** (not forwarded to the
      host `OpsCenter.Xmpp.Handler`). Non-reply stanzas fall through to the handler.

  The block therefore lives in the caller, not here and not in the session — this
  module never blocks. A `GenServer` owns the ETS table so it outlives any one
  `ask` caller; `register/resolve` hit the `:public` table directly (no GenServer
  round-trip on the hot path). If the owner isn't running (pure unit tests), the
  table is created lazily by the first caller — the API works either way.

  Session-crash fail-safe is **not** handled here: it is the caller's
  `Process.monitor(session)` in `ask/4` that converts a session `:DOWN` into the
  fail-safe default. This registry only routes live replies.
  """

  use GenServer

  alias OpsCenter.Xmpp.Reply

  require Logger

  @table __MODULE__

  # --- owner (keeps the ETS table alive across ask callers) ------------------

  @doc "Start the table-owning process (added to the host tree by `OpsCenter.Runtime.Application`)."
  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{}}
  end

  @doc """
  Ensure the backing table exists. Called from `init/1` (owned by the GenServer in
  a running app) and defensively from every public function (so pure unit tests
  that never start the owner still work — the first caller then owns it).
  """
  @spec ensure_table() :: :ok
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
          :ok
        rescue
          # Lost a race to another creator — the table now exists, which is all we need.
          ArgumentError -> :ok
        end

      _ref ->
        :ok
    end
  end

  # --- caller side (ask/4) ---------------------------------------------------

  @doc """
  Register `caller` as the waiter for `token`. Overwrites any prior holder.

  `peer` (a bare JID) + `kind` (`:chat` | `:groupchat`) enable the 1:1 peer
  fallback in `try_deliver/1`: a chat reply that echoes no `<thread>`/reply-id is
  still routed to a pending ask by who answered. `peer` is `nil` for groupchat.
  """
  @spec register(String.t(), pid(), String.t() | nil, :chat | :groupchat) :: :ok
  def register(token, caller \\ self(), peer \\ nil, kind \\ :chat) when is_binary(token) and is_pid(caller) do
    ensure_table()
    :ets.insert(@table, {token, caller, peer, kind})
    :ok
  end

  @doc "Drop a waiter registration (on reply, timeout, or session crash). Idempotent."
  @spec unregister(String.t()) :: :ok
  def unregister(token) when is_binary(token) do
    if table?(), do: :ets.delete(@table, token)
    :ok
  end

  @doc "Is a waiter currently registered for `token`?"
  @spec waiting?(String.t()) :: boolean()
  def waiting?(token) when is_binary(token), do: table?() and :ets.member(@table, token)

  # --- session side ----------------------------------------------------------

  @doc """
  Resolve the waiter for `token` with `text`, delivering `{:xmpp_reply, token,
  text}` to the blocked caller. Returns `:ok` if a waiter was found and delivered,
  `:no_waiter` otherwise.
  """
  @spec resolve(String.t(), String.t()) :: :ok | :no_waiter
  def resolve(token, text) when is_binary(token) do
    with true <- table?(),
         [{^token, caller, _peer, _kind}] <- :ets.lookup(@table, token) do
      :ets.delete(@table, token)
      send(caller, {:xmpp_reply, token, text})
      :ok
    else
      _ -> :no_waiter
    end
  end

  @doc """
  Consult the registry for an inbound `<message>` stanza. Extracts the correlation
  token(s) + body via `OpsCenter.Xmpp.Reply` and, if any hits a live waiter, resolves it
  and returns `:consumed`; otherwise `:pass` (the session then forwards to the host
  handler). Never raises — a matching failure degrades to `:pass`.
  """
  @spec try_deliver(Reply.element()) :: :consumed | :pass
  def try_deliver(message) do
    cond do
      not table?() ->
        :pass

      # A bounce/error carries our OWN <thread>+<body> back to us — it is never an
      # answer. Resolving on it would let an ask self-resolve with its own question
      # text on the sender's node. Never route an error stanza to a waiter.
      error_type?(message) ->
        :pass

      true ->
        # Only a message that actually carries an answer (a `<body>`) may resolve
        # an ask — chat-state / receipt / marker stanzas (no body) fall through to
        # the host handler, never spuriously satisfy a pending permission ask.
        case Reply.body(message) do
          nil -> :pass
          body -> deliver(message, body)
        end
    end
  rescue
    e ->
      Logger.warning("OpsCenter.Xmpp.Waiters.try_deliver failed: #{inspect(e)}")
      :pass
  end

  # Correlate a body-bearing reply to a waiter: first by an explicit token
  # (`<thread>` / XEP-0461 reply-id), then — for a 1:1 `<message type="chat">`
  # whose client echoed neither (Conversations/Monal on a plain reply) — by the
  # bare sender JID. BOTH paths are directional: the reply must come FROM the peer
  # the ask was addressed to. That is what stops our own outbound question (echoed
  # to a co-located recipient session, whose `from` is us, not the peer) from
  # self-resolving the ask.
  defp deliver(message, body) do
    from = message |> msg_from() |> bare_or_nil()

    case resolve_by_token(message, body, from) do
      :consumed -> :consumed
      :pass -> resolve_by_peer(message, body, from)
    end
  end

  defp resolve_by_token(message, body, from) do
    message
    |> Reply.tokens()
    |> Enum.reduce_while(:pass, fn token, _acc ->
      case resolve_directed(token, body, from) do
        :ok -> {:halt, :consumed}
        :no_waiter -> {:cont, :pass}
      end
    end)
  end

  # Token match, gated on directionality: resolve only if the sender is the peer we
  # asked. A waiter registered with no peer (direct `register/2`, e.g. tests) is not
  # constrained.
  defp resolve_directed(token, body, from) do
    with true <- table?(),
         [{^token, caller, peer, _kind}] <- :ets.lookup(@table, token),
         true <- peer_ok?(peer, from) do
      :ets.delete(@table, token)
      send(caller, {:xmpp_reply, token, body})
      :ok
    else
      _ -> :no_waiter
    end
  end

  defp peer_ok?(nil, _from), do: true
  defp peer_ok?(peer, from), do: peer == from

  # Peer fallback (1:1 chat only): the sender IS the correlation. Resolve when
  # exactly one chat ask is pending to that peer, so we never mis-route an
  # approve/deny between two concurrent asks to the same person.
  defp resolve_by_peer(_message, _body, nil), do: :pass

  defp resolve_by_peer({"message", attrs, _children}, body, from) do
    with "chat" <- Map.get(attrs, "type"),
         [token] <- pending_chat_tokens_for_peer(from),
         :ok <- resolve(token, body) do
      :consumed
    else
      _ -> :pass
    end
  end

  defp resolve_by_peer(_message, _body, _from), do: :pass

  # Tokens of chat asks still pending to `peer`. Exactly-one is the only safe case
  # to auto-route; 0 or >1 returns a non-singleton list and falls through to `:pass`.
  defp pending_chat_tokens_for_peer(peer) do
    if table?() do
      :ets.select(@table, [{{:"$1", :_, peer, :chat}, [], [:"$1"]}])
    else
      []
    end
  end

  defp error_type?({"message", attrs, _children}), do: Map.get(attrs, "type") == "error"
  defp error_type?(_), do: false

  defp msg_from({"message", attrs, _children}), do: Map.get(attrs, "from")
  defp msg_from(_), do: nil

  defp bare_or_nil(nil), do: nil
  defp bare_or_nil(jid), do: bare_jid(jid)

  defp bare_jid(jid), do: jid |> String.split("/", parts: 2) |> hd()

  defp table?, do: :ets.whereis(@table) != :undefined
end
