defmodule OpsCenter.Runtime.MetricsPlug do
  @moduledoc """
  Plug that can serve a Prometheus-compatible `/metrics` endpoint.

  ## Private by default (B-3251)

  Earlier versions answered `GET /metrics` to anyone, and apps typically mount
  it on their PUBLIC endpoint, so public sites served BEAM stats, the Erlang
  node name, the VM's internal IP and versions to the internet. It is now a pass-through — mounting it serves nothing — unless the
  app opts in:

      config :ops_center_runtime, :public_metrics, true

  and even then it answers only internal sources
  (`OpsCenter.Runtime.InternalNetwork`); anyone else gets a 404, so the path's
  existence is not confirmed. App metrics belong in the private push channel
  instead (`OpsCenter.Runtime.MetricsPusher`, B-3253); this plug is deprecated and
  apps should remove it from their endpoint.

  Exposes BEAM VM metrics, and optionally Phoenix/Ecto metrics if those
  applications are loaded. No external dependencies required — renders
  Prometheus text format directly.

  Mount in your Phoenix endpoint:

      # In endpoint.ex, before the router
      plug OpsCenter.Runtime.MetricsPlug

  The plug only responds to `GET /metrics` — all other requests pass through.

  ## Configuration

      config :ops_center_runtime,
        metrics_path: "/metrics"    # default

  ## Exposed Metrics

  ### BEAM VM
  - `beam_vm_memory_bytes` (gauge) — Memory by type (total, processes, ets, binary, atom, system)
  - `beam_vm_process_count` (gauge) — Current process count
  - `beam_vm_process_limit` (gauge) — Maximum process limit
  - `beam_vm_run_queue_length` (gauge) — Total scheduler run queue length
  - `beam_vm_scheduler_count` (gauge) — Online scheduler count
  - `beam_vm_atom_count` (gauge) — Current atom count
  - `beam_vm_port_count` (gauge) — Current port count
  - `beam_vm_ets_table_count` (gauge) — Current ETS table count
  - `beam_vm_uptime_seconds` (gauge) — VM uptime

  ### Application
  - `app_info` (gauge, always 1) — Labels: release, version, node, otp_release

  ### OpsCenter.Runtime (counters tracked in a persistent ETS table)
  - `ops_center_runtime_upgrades_total` (counter) — Hot upgrades performed (by result: success/failure)
  - `ops_center_runtime_upgrade_duration_ms` (gauge) — Duration of last upgrade
  - `ops_center_runtime_modules_reloaded_total` (counter) — Total modules reloaded across all upgrades
  """

  @behaviour Plug

  @ets_table :ops_center_runtime_metrics

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "GET", request_path: path} = conn, opts) do
    metrics_path = Application.get_env(:ops_center_runtime, :metrics_path, "/metrics")

    # The path check comes FIRST: this runs in the endpoint pipeline and sees
    # every request, so anything but the metrics path must pass through
    # untouched (an unscoped guard 404'd a whole site on 2026-08-30).
    cond do
      path != metrics_path -> conn
      not public_metrics?(opts) -> conn
      not OpsCenter.Runtime.InternalNetwork.internal?(conn.remote_ip) -> not_found(conn)
      true -> serve(conn)
    end
  end

  def call(conn, _opts), do: conn

  defp public_metrics?(opts),
    do:
      Keyword.get(List.wrap(opts), :public_metrics, Application.get_env(:ops_center_runtime, :public_metrics, false)) ==
        true

  defp not_found(conn) do
    conn
    |> Plug.Conn.send_resp(404, "Not Found")
    |> Plug.Conn.halt()
  end

  defp serve(conn) do
    conn
    |> Plug.Conn.put_resp_header("content-type", "text/plain; version=0.0.4; charset=utf-8")
    |> Plug.Conn.send_resp(200, render_metrics())
    |> Plug.Conn.halt()
  end

  # --- Telemetry attachment (called from Application.start) ---

  @doc false
  def attach_telemetry do
    ensure_ets_table()

    :telemetry.attach_many(
      "ops-center-runtime-metrics",
      [
        [:ops_center_runtime, :upgrade, :stop],
        [:ops_center_runtime, :upgrade, :exception]
      ],
      &__MODULE__.handle_telemetry_event/4,
      nil
    )
  end

  @doc false
  def handle_telemetry_event([:ops_center_runtime, :upgrade, :stop], measurements, _meta, _config) do
    :ets.update_counter(@ets_table, :upgrades_success, 1, {:upgrades_success, 0})

    :ets.update_counter(
      @ets_table,
      :modules_reloaded_total,
      measurements[:modules_reloaded] || 0,
      {:modules_reloaded_total, 0}
    )

    duration_ms = System.convert_time_unit(measurements[:duration] || 0, :native, :millisecond)
    :ets.insert(@ets_table, {:last_upgrade_duration_ms, duration_ms})
  end

  def handle_telemetry_event([:ops_center_runtime, :upgrade, :exception], _measurements, _meta, _config) do
    :ets.update_counter(@ets_table, :upgrades_failure, 1, {:upgrades_failure, 0})
  end

  defp ensure_ets_table do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [:named_table, :public, :set])

      _ref ->
        :ok
    end
  end

  # --- Metric rendering ---

  defp render_metrics do
    [
      render_vm_memory(),
      render_vm_processes(),
      render_vm_schedulers(),
      render_vm_system(),
      render_app_info(),
      render_upgrade_metrics()
    ]
    |> List.flatten()
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp render_vm_memory do
    memory = :erlang.memory()

    [
      "# HELP beam_vm_memory_bytes BEAM VM memory usage by type.",
      "# TYPE beam_vm_memory_bytes gauge",
      ~s(beam_vm_memory_bytes{type="total"} #{memory[:total]}),
      ~s(beam_vm_memory_bytes{type="processes"} #{memory[:processes]}),
      ~s(beam_vm_memory_bytes{type="ets"} #{memory[:ets]}),
      ~s(beam_vm_memory_bytes{type="binary"} #{memory[:binary]}),
      ~s(beam_vm_memory_bytes{type="atom"} #{memory[:atom]}),
      ~s(beam_vm_memory_bytes{type="system"} #{memory[:system]})
    ]
  end

  defp render_vm_processes do
    [
      "# HELP beam_vm_process_count Current number of BEAM processes.",
      "# TYPE beam_vm_process_count gauge",
      "beam_vm_process_count #{:erlang.system_info(:process_count)}",
      "# HELP beam_vm_process_limit Maximum number of BEAM processes.",
      "# TYPE beam_vm_process_limit gauge",
      "beam_vm_process_limit #{:erlang.system_info(:process_limit)}"
    ]
  end

  defp render_vm_schedulers do
    run_queue_lengths = :erlang.statistics(:run_queue_lengths_all)

    total_run_queue =
      case run_queue_lengths do
        list when is_list(list) -> Enum.sum(list)
        {tuple_val, _} -> Enum.sum(Tuple.to_list(tuple_val))
        tuple_val when is_tuple(tuple_val) -> Enum.sum(Tuple.to_list(tuple_val))
      end

    [
      "# HELP beam_vm_run_queue_length Total scheduler run queue length.",
      "# TYPE beam_vm_run_queue_length gauge",
      "beam_vm_run_queue_length #{total_run_queue}",
      "# HELP beam_vm_scheduler_count Number of online schedulers.",
      "# TYPE beam_vm_scheduler_count gauge",
      "beam_vm_scheduler_count #{:erlang.system_info(:schedulers_online)}"
    ]
  end

  defp render_vm_system do
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    [
      "# HELP beam_vm_atom_count Current number of atoms.",
      "# TYPE beam_vm_atom_count gauge",
      "beam_vm_atom_count #{:erlang.system_info(:atom_count)}",
      "# HELP beam_vm_port_count Current number of ports.",
      "# TYPE beam_vm_port_count gauge",
      "beam_vm_port_count #{:erlang.system_info(:port_count)}",
      "# HELP beam_vm_ets_table_count Current number of ETS tables.",
      "# TYPE beam_vm_ets_table_count gauge",
      "beam_vm_ets_table_count #{length(:ets.all())}",
      "# HELP beam_vm_uptime_seconds VM uptime in seconds.",
      "# TYPE beam_vm_uptime_seconds gauge",
      "beam_vm_uptime_seconds #{div(uptime_ms, 1000)}"
    ]
  end

  defp render_app_info do
    otp_app = Application.get_env(:ops_center_runtime, :otp_app)

    version =
      if otp_app do
        case Application.spec(otp_app, :vsn) do
          nil -> "unknown"
          vsn -> to_string(vsn)
        end
      else
        "unknown"
      end

    release = System.get_env("RELEASE_NAME") || "dev"
    node_name = to_string(node())
    otp_release = to_string(:erlang.system_info(:otp_release))

    [
      "# HELP app_info Application metadata. Always 1.",
      "# TYPE app_info gauge",
      ~s(app_info{release="#{release}",version="#{version}",node="#{node_name}",otp_release="#{otp_release}"} 1)
    ]
  end

  defp render_upgrade_metrics do
    success = ets_get(:upgrades_success, 0)
    failure = ets_get(:upgrades_failure, 0)
    last_duration = ets_get(:last_upgrade_duration_ms, 0)
    modules_total = ets_get(:modules_reloaded_total, 0)

    [
      "# HELP ops_center_runtime_upgrades_total Total hot code upgrades performed.",
      "# TYPE ops_center_runtime_upgrades_total counter",
      ~s(ops_center_runtime_upgrades_total{result="success"} #{success}),
      ~s(ops_center_runtime_upgrades_total{result="failure"} #{failure}),
      "# HELP ops_center_runtime_upgrade_duration_ms Duration of last hot upgrade in milliseconds.",
      "# TYPE ops_center_runtime_upgrade_duration_ms gauge",
      "ops_center_runtime_upgrade_duration_ms #{last_duration}",
      "# HELP ops_center_runtime_modules_reloaded_total Total modules reloaded across all upgrades.",
      "# TYPE ops_center_runtime_modules_reloaded_total counter",
      "ops_center_runtime_modules_reloaded_total #{modules_total}"
    ]
  end

  defp ets_get(key, default) do
    case :ets.whereis(@ets_table) do
      :undefined ->
        default

      _ref ->
        case :ets.lookup(@ets_table, key) do
          [{^key, value}] -> value
          [] -> default
        end
    end
  end
end
