defmodule OpsCenter.Runtime.Xmpp do
  @moduledoc """
  Fleet-standard XMPP surface — epic B-513, WD (B-534).

  Every app already embeds `:ops_center_runtime`, so this thin re-export lets a host
  open a session and send/ask over the `OpsCenter.Xmpp.*` client **without reaching into
  its internals**. It is the counterpart to `OpsCenter.Runtime.HeartbeatSender` /
  `OpsCenter.Runtime.VictoriaLogsLogger`: capability ships everywhere, but stays a
  genuine no-op until a host opts in via config.

  ## Disabled by default

  No config, no `enabled: true`, or a blank JID/password ⇒ `child_specs/0` returns
  `[]` and `OpsCenter.Runtime.Application` starts **no** session. A host that never
  configures XMPP runs nothing extra (only the tiny always-on `OpsCenter.Xmpp.Waiters`
  table owner, which does no IO). Nothing forces a host onto the bus.

  ## Config

      config :ops_center_runtime, OpsCenter.Runtime.Xmpp,
        enabled: true,
        jid: "agent-7@chat.example.org",       # or env XMPP_JID
        password: "…",                      # or env XMPP_PASSWORD / the secret bundle
        host: "chat.example.org",               # optional; default = JID domain
        port: 5222,                          # optional
        tls: :starttls,                      # optional; :starttls | :direct | :none
        rooms: [{"#ops@conference.chat.example.org", "deploy-bot"}],  # optional auto-join
        handler: MyApp.XmppHandler,          # optional OpsCenter.Xmpp.Handler impl
        handler_context: %{…},               # optional opaque term
        presence: [show: :available],        # optional initial presence
        name: OpsCenter.Xmpp.Session               # optional registered name (the default)

  Credentials mirror the repo's env/secret conventions: `:jid`/`:password` may be
  given inline, else they are read from `XMPP_JID` / `XMPP_PASSWORD` — which
  `OpsCenter.Runtime.Secrets` applies from the sealed bundle at boot (off-disk), exactly
  like `HEARTBEAT_TOKEN`. Reconnect/backoff is WB (B-532); this slice just opens a
  session from config.
  """

  alias OpsCenter.Xmpp.Client
  alias OpsCenter.Xmpp.Session

  @default_name Session

  # --- supervision (called by OpsCenter.Runtime.Application) ----------------------

  @doc """
  Child specs for the host supervision tree: the configured session when enabled,
  else `[]`. `OpsCenter.Runtime.Application` splices this into its children.
  """
  @spec child_specs() :: [Supervisor.child_spec() | {module(), term()}]
  def child_specs do
    cfg = config()

    if enabled?(cfg) do
      [{Session, session_opts(cfg)}]
    else
      []
    end
  end

  @doc "Is a config-managed session enabled and fully configured?"
  @spec enabled?() :: boolean()
  def enabled?, do: enabled?(config())

  # --- re-exported ops (target the config-managed default session) -----------

  @doc "Open an ad-hoc session outside the config-managed one (see `OpsCenter.Xmpp.Session`)."
  @spec open_session(keyword()) :: :gen_statem.start_ret()
  def open_session(opts), do: Session.start_link(opts)

  @doc "Send a 1:1 chat message via the default session."
  @spec send_message(String.t(), String.t(), keyword()) :: :ok
  def send_message(to, body, opts \\ []), do: Client.send_message(session_ref(), to, body, opts)

  @doc "Send a groupchat message to a MUC room via the default session."
  @spec send_groupchat(String.t(), String.t(), keyword()) :: :ok
  def send_groupchat(room, body, opts \\ []), do: Client.send_groupchat(session_ref(), room, body, opts)

  @doc "Join a MUC room as `nick` via the default session."
  @spec join_muc(String.t(), String.t()) :: :ok
  def join_muc(room, nick), do: Client.join_muc(session_ref(), room, nick)

  @doc "Update presence on the default session."
  @spec set_presence(keyword()) :: :ok
  def set_presence(opts), do: Client.set_presence(session_ref(), opts)

  @doc "Ask a human a question over the default session and block on the reply (see `OpsCenter.Xmpp.Client.ask/4`)."
  @spec ask(String.t(), String.t(), keyword()) :: Client.ask_result()
  def ask(to, question, opts \\ []), do: Client.ask(session_ref(), to, question, opts)

  @doc "The registered name of the config-managed session."
  @spec session_ref() :: atom()
  def session_ref, do: Keyword.get(config(), :name, @default_name)

  # --- config helpers --------------------------------------------------------

  defp config, do: Application.get_env(:ops_center_runtime, __MODULE__, [])

  defp enabled?(cfg) do
    Keyword.get(cfg, :enabled, false) and present?(jid(cfg)) and present?(password(cfg))
  end

  defp session_opts(cfg) do
    [
      name: Keyword.get(cfg, :name, @default_name),
      jid: jid(cfg),
      password: password(cfg)
    ]
    |> put_opt(:host, Keyword.get(cfg, :host))
    |> put_opt(:port, Keyword.get(cfg, :port))
    |> put_opt(:tls, Keyword.get(cfg, :tls))
    |> put_opt(:rooms, Keyword.get(cfg, :rooms))
    |> put_opt(:handler, Keyword.get(cfg, :handler))
    |> put_opt(:handler_context, Keyword.get(cfg, :handler_context))
    |> put_opt(:presence, Keyword.get(cfg, :presence))
  end

  defp jid(cfg), do: Keyword.get(cfg, :jid) || System.get_env("XMPP_JID")
  defp password(cfg), do: Keyword.get(cfg, :password) || System.get_env("XMPP_PASSWORD")

  defp put_opt(opts, _key, nil), do: opts
  defp put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(v) when is_binary(v), do: true
  defp present?(_), do: false
end
