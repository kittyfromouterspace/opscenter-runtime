defmodule OpsCenter.Xmpp.Client do
  @moduledoc """
  Public send-side API over a running `OpsCenter.Xmpp.Session` — epic B-513, WA (B-531).

  Thin helpers that build a stanza with `OpsCenter.Xmpp.Stanza` and hand it to the
  session. The session ref is whatever `OpsCenter.Xmpp.Session.start_link/1` returned
  (a pid or a registered name).

  The **request/reply** helper `ask/4` — send a question and block on the human's
  reply, with a bounded timeout and a fail-safe default — is **WC (B-533)**; see
  its own docs below.
  """

  alias OpsCenter.Xmpp.Reply
  alias OpsCenter.Xmpp.Session
  alias OpsCenter.Xmpp.Stanza
  alias OpsCenter.Xmpp.Waiters

  require Logger

  # 10 minutes — long enough for a human to notice a phone push and answer, short
  # enough that a wedged/unanswered ask can never hang an agent forever (doc §5.2).
  @default_timeout 600_000

  @doc "Send a 1:1 chat message."
  @spec send_message(:gen_statem.server_ref(), String.t(), String.t(), keyword()) :: :ok
  def send_message(session, to, body, opts \\ []) do
    Session.send_stanza(session, Stanza.message(to, body, Keyword.put_new(opts, :type, :chat)))
  end

  @doc "Send a groupchat message to a MUC room JID."
  @spec send_groupchat(:gen_statem.server_ref(), String.t(), String.t(), keyword()) :: :ok
  def send_groupchat(session, room, body, opts \\ []) do
    Session.send_stanza(session, Stanza.message(room, body, Keyword.put(opts, :type, :groupchat)))
  end

  @doc "Join a MUC room as `nick`."
  @spec join_muc(:gen_statem.server_ref(), String.t(), String.t()) :: :ok
  def join_muc(session, room, nick) do
    Session.send_stanza(session, Stanza.muc_join(room, nick))
  end

  @doc "Update presence (e.g. `show: :dnd, status: \"awaiting approval\"`)."
  @spec set_presence(:gen_statem.server_ref(), keyword()) :: :ok
  def set_presence(session, opts) do
    Session.send_stanza(session, Stanza.presence(opts))
  end

  # --- request/reply (WC / B-533) --------------------------------------------

  @typedoc "Outcome of `ask/4`."
  @type ask_result :: {:ok, String.t()} | {:ok, :approved} | {:ok, :denied} | {:timeout, term()}

  @doc """
  Ask a human a question over XMPP and **block the calling process** until they
  answer, a timeout elapses, or the session dies — whichever comes first. The
  agent never hangs: every non-answer path returns the fail-safe default.

      ask(session, to_jid_or_room, question, opts) ::
        {:ok, reply_text} | {:ok, :approved} | {:ok, :denied} | {:timeout, default}

  ## The isolation contract (doc §5.3)

  The blocking `receive` runs **in the caller's process**, not the session's — so
  it is the caller's loop that suspends while the session keeps servicing the
  socket. Correlation is via `OpsCenter.Xmpp.Waiters`: this function registers its token
  → `self()` before sending, and the session's inbound path (`try_deliver/1`)
  routes the matching reply back with `send(caller, {:xmpp_reply, token, text})`.

  Three ways out, all bounded:

    * **reply** — the human answered; interpret it (below).
    * **timeout** — `opts[:timeout]` (default 10 min) elapsed → `{:timeout, default}`.
    * **session crash** — the caller monitors the session; a `:DOWN` releases it
      immediately with `{:timeout, default}` (fail-safe), so an agent proceeds on
      the default rather than blocking on a dead connection.

  ## Options

    * `:mode` — `:permission` (default) parses the reply into `:approved`/`:denied`;
      `:freeform` returns the raw reply text.
    * `:default` — the fail-safe returned on timeout/crash. Defaults to `:denied`
      for `:permission`, `nil` for `:freeform` (pass your own fallback).
    * `:type` — `:chat` (default, 1:1) or `:groupchat` (a MUC room).
    * `:timeout` — ms to wait before falling back. Default `#{@default_timeout}`.
    * `:token` — override the correlation token (else a random one is generated).
    * `:affordance` — for `:permission`, append a plain-text "reply approve / deny"
      hint (default `true`; stock clients render only plain text).

  For `:permission`, an unrecognised reply (neither an approve nor a deny form) is
  returned verbatim as `{:ok, text}` so the caller can decide what to do with it.
  """
  @spec ask(:gen_statem.server_ref(), String.t(), String.t(), keyword()) :: ask_result()
  def ask(session, to, question, opts \\ []) do
    mode = Keyword.get(opts, :mode, :permission)
    type = Keyword.get(opts, :type, :chat)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    default = Keyword.get(opts, :default, default_for(mode))
    token = Keyword.get(opts, :token) || gen_token()

    # Record the peer we asked so the reply must come back FROM them
    # (directionality) — our own question, echoed to a co-located recipient or
    # bounced as an error, carries the same token but a different `from` and must
    # not self-resolve the ask. For groupchat the peer is the room's bare JID.
    Waiters.register(token, self(), bare_jid(to), type)
    mref = monitor_session(session)
    send_question(session, to, question, type, mode, token, opts)

    outcome =
      receive do
        {:xmpp_reply, ^token, text} -> {:reply, text}
        {:DOWN, ^mref, :process, _pid, _reason} -> :session_down
      after
        timeout -> :expired
      end

    if mref, do: Process.demonitor(mref, [:flush])
    Waiters.unregister(token)

    case outcome do
      {:reply, text} -> interpret(text, mode)
      :session_down -> {:timeout, default}
      :expired -> {:timeout, default}
    end
  end

  # Monitor the session so its crash releases an in-flight ask with the fail-safe.
  # A ref that can't resolve to a pid yields `nil`; the `^nil` DOWN clause then
  # simply never fires (reply/timeout still apply).
  defp monitor_session(session) do
    case GenServer.whereis(session) do
      pid when is_pid(pid) -> Process.monitor(pid)
      _ -> nil
    end
  end

  # Bare JID (strip any resource) — the key for the 1:1 peer-fallback correlation
  # (OpsCenter.Xmpp.Waiters), so a phone reply that echoes no thread/reply-id still finds
  # its pending ask by who answered.
  defp bare_jid(jid), do: jid |> to_string() |> String.split("/", parts: 2) |> hd()

  # Fire-and-forget the question, stamped with the correlation token on every field
  # a client might echo back (stanza `id`, XEP-0359 `origin-id`, `<thread>`). A send
  # failure must not raise out of `ask/4` — the caller still blocks to its timeout
  # and falls back safely.
  defp send_question(session, to, question, type, mode, token, opts) do
    body = render(question, mode, opts)
    stanza = Stanza.message(to, body, type: type, id: token, origin_id: token, thread: token)
    Session.send_stanza(session, stanza)
  rescue
    e -> Logger.warning("OpsCenter.Xmpp ask send failed: #{inspect(e)}")
  end

  defp render(question, :permission, opts) do
    if Keyword.get(opts, :affordance, true) do
      question <> "\n\n(reply: approve / deny)"
    else
      question
    end
  end

  defp render(question, _mode, _opts), do: question

  defp interpret(text, :permission) do
    case Reply.parse_permission(text) do
      :approved -> {:ok, :approved}
      :denied -> {:ok, :denied}
      :unknown -> {:ok, text}
    end
  end

  defp interpret(text, _freeform), do: {:ok, text}

  defp default_for(:permission), do: :denied
  defp default_for(_freeform), do: nil

  defp gen_token do
    "ask-" <> (9 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))
  end
end
