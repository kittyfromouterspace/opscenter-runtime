defmodule OpsCenter.Runtime do
  @moduledoc """
  Hot code upgrade and observability library for BEAM applications on Firecracker VMs.

  Provides zero-downtime code upgrades by swapping .beam files in a running
  BEAM VM, preserving all active WebSocket, LiveView, and streaming connections.

  Also provides shared observability primitives for all managed applications:
  health checks, Prometheus metrics, structured syslog shipping, and telemetry events.

  ## Integration

  Add to your project's dependencies:

      {:ops_center_runtime, path: "../ops_center_runtime"}

  Mount the plugs in your Phoenix endpoint (before the router):

      # Health check — responds to GET /health
      plug OpsCenter.Runtime.HealthPlug

      # Prometheus metrics — responds to GET /metrics
      plug OpsCenter.Runtime.MetricsPlug

      # Hot upgrade API — /runtime-upgrade/*, OFF unless upgrade_enabled: true
      forward "/runtime-upgrade", OpsCenter.Runtime.Plug

  The hot upgrade endpoint answers 404 to every request until it is enabled
  explicitly (`upgrade_enabled: true`); mount it only in apps that use hot
  upgrades. When enabled, `POST /apply` accepts only a `.tar.gz` inside
  `upgrade_dir`. See `OpsCenter.Runtime.Plug`.

  Configure in runtime.exs:

      config :ops_center_runtime,
        upgrade_enabled: false,
        auth_token: System.get_env("UPGRADE_AUTH_TOKEN"),
        upgrade_dir: "/var/lib/ops_center_runtime/upgrades",
        pubsub: MyApp.PubSub,
        otp_app: :my_app,
        release_lib: "/opt/app/lib",
        health_path: "/health",
        metrics_path: "/metrics",
        health_checks: [MyApp.DbHealthCheck]  # optional custom checks

  ## Observability Features

  - **Health checks** (`OpsCenter.Runtime.HealthPlug`) — VM stats, cluster status,
    custom checks via `OpsCenter.Runtime.HealthCheck` behaviour
  - **Prometheus metrics** (`OpsCenter.Runtime.MetricsPlug`) — BEAM VM metrics,
    app info, upgrade counters. Scraped by VictoriaMetrics.
  - **Syslog shipping** (`OpsCenter.Runtime.SyslogLogger`) — Structured log
    metadata (app, version, node, request_id) for VictoriaLogs indexing
  - **Telemetry events** (`OpsCenter.Runtime.Telemetry`) — Standard `:telemetry`
    events for upgrades, suspends, reloads, resumes, and health checks

  ## Limitations

  Hot upgrades cannot handle:
  - Supervision tree changes (adding/removing children)
  - Application config changes (runtime.exs)
  - Dependency additions or removals
  - OTP/Elixir version upgrades
  - NIF/native code changes

  These require a traditional cold deploy (VM swap).
  """

  alias OpsCenter.Runtime.Upgrader

  defdelegate hot_upgrade(tarball_path, opts \\ []), to: Upgrader
  defdelegate replay_upgrade_startup(opts \\ []), to: Upgrader
  defdelegate status(), to: Upgrader
  defdelegate clear_marker(), to: Upgrader

  @doc """
  Run the shared quality gate for a repo.

  See `OpsCenter.Runtime.QualityGate` for the full contract.
  """
  defdelegate quality_gate(repo, opts \\ []), to: OpsCenter.Runtime.QualityGate, as: :run

  @doc """
  Subscribe to upgrade events via Phoenix.PubSub.

  Receives messages of the form:
    %{event: :code_upgraded, otp_app: :my_app, timestamp: 1234567890}
  """
  def subscribe(pubsub) do
    Phoenix.PubSub.subscribe(pubsub, "ops_center_runtime:reload")
  end
end
