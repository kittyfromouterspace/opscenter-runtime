defmodule OpsCenter.Runtime.HealthPlug do
  @moduledoc """
  Plug that serves a health check endpoint for OpsCenter monitoring.

  Returns BEAM VM stats, application info, and cluster connectivity status.
  OpsCenter polls this every 60 seconds on each project's `health_path`.

  Mount in your Phoenix endpoint:

      # In endpoint.ex, before the router
      plug OpsCenter.Runtime.HealthPlug

  The plug only responds to `GET /health` — all other requests pass through.

  ## Configuration

      config :ops_center_runtime,
        health_path: "/health",                 # default
        otp_app: :my_app,                       # used to report app name
        health_checks: [MyApp.CustomCheck],     # optional custom checks (see below)
        custom_checks_mode: :informational      # default; or :strict

  ## Custom checks — modes

  Two modes control how custom-check results flow into the HTTP status:

    * `:informational` (default since 0.5.0) — Custom check results
      appear in the response body's `checks` map. **They do NOT affect
      the top-level `status` or the HTTP status code.** A failing
      check is observable but does not flip `/health` to 503. This is
      the right setting when an upstream load balancer (HAProxy) uses
      `/health` as a *liveness* probe and the project wants
      readiness-style observability without entangling the two.

    * `:strict` — Any failing custom check flips the top-level
      `status` to `"degraded"` and the HTTP response to 503. Use this
      when `/health` is genuinely a readiness probe and the operator
      *wants* the load balancer to yank the backend on a check failure.

  The default changed from `:strict` to `:informational` in 0.5.0
  after a production incident where strict-default `/health`
  meant a single Patroni failover blip yanked the backend for ~30s
  of user-visible 503s. The contract for liveness probes is
  "is this process bound and accepting connections?" — one question.
  Readiness deserves its own endpoint when needed.

  Migration: projects that *want* the old strict behaviour MUST set
  `custom_checks_mode: :strict` explicitly. Without setting it,
  custom checks become observability-only.

  ## Custom Health Checks

  Implement the `OpsCenter.Runtime.HealthCheck` behaviour to add application-specific
  checks (database connectivity, external service reachability, etc.):

      defmodule MyApp.DbHealthCheck do
        @behaviour OpsCenter.Runtime.HealthCheck

        @impl true
        def check do
          case MyApp.Repo.query("SELECT 1") do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, "database: \#{inspect(reason)}"}
          end
        end

        @impl true
        def name, do: "database"
      end

  Then register:

      config :ops_center_runtime, health_checks: [MyApp.DbHealthCheck]
  """

  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%{method: "GET", request_path: path} = conn, _opts) do
    health_path = Application.get_env(:ops_center_runtime, :health_path, "/health")

    if path == health_path do
      start_time = System.monotonic_time()
      response = build_health_response()
      duration = System.monotonic_time() - start_time

      status_atom = if response.status == "ok", do: :ok, else: :degraded

      :telemetry.execute(
        [:ops_center_runtime, :health_check, :stop],
        %{duration: duration},
        %{status: status_atom}
      )

      http_status = if response.status == "ok", do: 200, else: 503

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(http_status, Jason.encode!(response))
      |> Plug.Conn.halt()
    else
      conn
    end
  end

  def call(conn, _opts), do: conn

  defp build_health_response do
    vm = vm_stats()
    app = app_info()
    cluster = cluster_info()
    custom_checks = run_custom_checks()
    mode = Application.get_env(:ops_center_runtime, :custom_checks_mode, :informational)

    # In :informational mode (default), custom-check failures do NOT
    # influence the top-level status — they're observability only.
    # In :strict mode, any failing check flips status to "degraded"
    # and the HTTP response to 503.
    #
    # The default changed from :strict to :informational in 0.5.0 after
    # a production incident: a single Patroni blip flipping
    # /health to 503 yanked the HAProxy backend for ~30s.
    overall_status =
      case mode do
        :strict ->
          if Enum.all?(custom_checks, fn {_name, result} -> result == :ok end),
            do: "ok",
            else: "degraded"

        _informational ->
          "ok"
      end

    checks_map =
      Map.new(custom_checks, fn
        {name, :ok} -> {name, %{status: "ok"}}
        {name, {:error, reason}} -> {name, %{status: "error", message: reason}}
      end)

    response = %{
      status: overall_status,
      app: app,
      vm: vm,
      cluster: cluster
    }

    if map_size(checks_map) > 0 do
      Map.put(response, :checks, checks_map)
    else
      response
    end
  end

  defp vm_stats do
    memory = :erlang.memory()
    run_queue_lengths = :erlang.statistics(:run_queue_lengths_all)

    run_queue_list =
      case run_queue_lengths do
        list when is_list(list) -> list
        {tuple_val, _} -> Tuple.to_list(tuple_val)
        tuple_val when is_tuple(tuple_val) -> Tuple.to_list(tuple_val)
      end

    %{
      uptime_seconds: uptime_seconds(),
      process_count: :erlang.system_info(:process_count),
      process_limit: :erlang.system_info(:process_limit),
      memory_mb: %{
        total: div(memory[:total], 1_048_576),
        processes: div(memory[:processes], 1_048_576),
        ets: div(memory[:ets], 1_048_576),
        binary: div(memory[:binary], 1_048_576),
        atom: div(memory[:atom], 1_048_576)
      },
      run_queue: Enum.sum(run_queue_list),
      schedulers: :erlang.system_info(:schedulers_online),
      otp_release: to_string(:erlang.system_info(:otp_release))
    }
  end

  defp app_info do
    otp_app = Application.get_env(:ops_center_runtime, :otp_app)

    version =
      if otp_app do
        case Application.spec(otp_app, :vsn) do
          nil -> nil
          vsn -> to_string(vsn)
        end
      end

    info = %{
      node: to_string(node()),
      release: System.get_env("RELEASE_NAME"),
      version: version
    }

    # Add upgrade status
    upgrade_status = OpsCenter.Runtime.Upgrader.status()

    if upgrade_status.has_pending_upgrade do
      Map.put(info, :pending_upgrade, true)
    else
      info
    end
  end

  defp cluster_info do
    connected = Node.list()
    expected = expected_cluster_nodes()

    info = %{
      self: to_string(node()),
      connected_nodes: Enum.map(connected, &to_string/1),
      connected_count: length(connected)
    }

    if expected do
      missing = Enum.reject(expected, fn n -> n == node() or n in connected end)

      info
      |> Map.put(:expected_count, length(expected) - 1)
      |> Map.put(:missing_nodes, Enum.map(missing, &to_string/1))
    else
      info
    end
  end

  defp expected_cluster_nodes do
    case System.get_env("CLUSTER_NODES") do
      nil ->
        nil

      "" ->
        nil

      nodes_str ->
        nodes_str
        |> String.split(",", trim: true)
        |> Enum.map(&String.to_atom(String.trim(&1)))
    end
  end

  defp run_custom_checks do
    checks = Application.get_env(:ops_center_runtime, :health_checks, [])

    Enum.map(checks, fn check_mod ->
      try do
        case check_mod.check() do
          :ok -> {check_mod.name(), :ok}
          {:error, reason} -> {check_mod.name(), {:error, reason}}
        end
      rescue
        e -> {check_mod.name(), {:error, Exception.message(e)}}
      catch
        _, reason -> {check_mod.name(), {:error, inspect(reason)}}
      end
    end)
  end

  defp uptime_seconds do
    {uptime_ms, _} = :erlang.statistics(:wall_clock)
    div(uptime_ms, 1000)
  end
end
