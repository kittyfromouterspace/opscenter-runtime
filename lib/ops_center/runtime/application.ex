defmodule OpsCenter.Runtime.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Boot-time secret bundle MUST be applied before anything reads
    # System env (Cluster.Connector reads CLUSTER_NODES; downstream
    # Phoenix/Ecto config in the host app reads via runtime.exs which
    # already ran but System.put_env still flows through to subsequent
    # `System.get_env` calls). bootstrap! is a no-op if no OpsCenter
    # URL is discovered — legacy env-file mode keeps working.
    OpsCenter.Runtime.Secrets.bootstrap!()

    OpsCenter.Runtime.MetricsPlug.attach_telemetry()

    children =
      [
        OpsCenter.Runtime.Cluster.Connector,
        # In-VM heartbeat sender (manifest §3.3). Reports app-level health
        # + cluster_peers to OpsCenter so /drift can see whether the
        # Erlang cluster is actually formed. Started for every project
        # that depends on ops_center_runtime — no per-project copy or wiring
        # required. Reads HEARTBEAT_ENDPOINT/TOKEN/PROJECT_SLUG from env;
        # if any are blank the sender is started but its tick no-ops.
        OpsCenter.Runtime.HeartbeatSender,
        # B-3253: private metrics, PUSHED to OpsCenter over the project's
        # capability grant — no inbound endpoint. Collectors run in tasks under
        # this supervisor so a crashing one never takes the pusher with it.
        # No-op without METRICS_ENDPOINT/HEARTBEAT_ENDPOINT + HEARTBEAT_TOKEN.
        {Task.Supervisor, name: OpsCenter.Runtime.MetricsTaskSupervisor},
        OpsCenter.Runtime.MetricsPusher,
        # B-3242: in-memory page-view counts (one ETS table, reset at UTC
        # midnight). Always started; recording is a no-op unless enabled.
        OpsCenter.Runtime.Analytics,
        # XMPP request/reply correlation registry (B-513 WC). Tiny ETS-table
        # owner, no IO — always on so `OpsCenter.Xmpp.Client.ask/4` works whether the
        # session is config-managed or a host-opened one. A genuine no-op until
        # an `ask` is in flight.
        OpsCenter.Xmpp.Waiters
      ] ++ xmpp_children() ++ log_children()

    result = Supervisor.start_link(children, strategy: :one_for_one, name: OpsCenter.Runtime.Supervisor)

    # Install log handlers AFTER the supervisor so the VictoriaLogs Shipper the
    # handler casts to is already running.
    install_log_handlers()

    result
  end

  # B-313 option (b): log transport. `:victoria_http` (default in releases) ships
  # in-VM logs straight to the host's VictoriaLogs as structured JSON (queryable
  # `service`/`artifact_hash`/`component` fields). `:syslog` is the legacy UDP →
  # host rsyslog path (the safe revert). `:both` double-ships during a transition;
  # `:none` disables. Override: `config :ops_center_runtime, :log_transport, :syslog`.
  defp transport do
    Application.get_env(:ops_center_runtime, :log_transport) ||
      if is_binary(System.get_env("RELEASE_NAME")), do: :victoria_http, else: :none
  end

  # XMPP session (B-513 WD). `[]` unless a host opts in via
  # `config :ops_center_runtime, OpsCenter.Runtime.Xmpp, enabled: true, ...` with a
  # JID + password — disabled-by-default is a genuine no-op.
  defp xmpp_children, do: OpsCenter.Runtime.Xmpp.child_specs()

  defp log_children do
    if transport() in [:victoria_http, :both] do
      [OpsCenter.Runtime.VictoriaLogsLogger.Shipper]
    else
      []
    end
  end

  defp install_log_handlers do
    t = transport()

    if t in [:victoria_http, :both] do
      safe_add_handler(:runtime_victoria, OpsCenter.Runtime.VictoriaLogsLogger)
    end

    if t in [:syslog, :both] do
      safe_add_handler(:runtime_syslog, OpsCenter.Runtime.SyslogLogger)
    end

    :ok
  end

  defp safe_add_handler(id, mod) do
    :logger.add_handler(id, mod, %{})
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end
end
