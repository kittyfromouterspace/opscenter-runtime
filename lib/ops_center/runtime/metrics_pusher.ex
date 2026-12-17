defmodule OpsCenter.Runtime.MetricsPusher do
  @moduledoc """
  Pushes the app's metrics to OpsCenter (B-3253). There is no inbound metrics
  endpoint: privacy comes from the push being authenticated by the project's
  own capability grant (see `OpsCenter.Runtime.Metrics`).

  Started by `OpsCenter.Runtime.Application`, like `HeartbeatSender`. Every
  `interval_ms` (default 60 s):

    1. runs the built-in `Metrics.BeamCollector` plus every module in
       `config :ops_center_runtime, :metrics_collectors`, each in its own task under
       `collector_timeout_ms` (default 5 s) — a failing or slow collector is
       skipped and counted in `opscenter_collector_errors{collector=…}`;
    2. validates the payload with the same `Metrics.validate_payload/1`
       OpsCenter enforces (an invalid push is logged and not sent);
    3. POSTs it as its OWN request — never inside the heartbeat, which stays
       small and liveness-critical (B-201/B-284).

  ## Configuration (OS env, written by OpsCenter's EnvBuilder)

      METRICS_ENDPOINT   default: HEARTBEAT_ENDPOINT with /heartbeat → /metrics
      HEARTBEAT_TOKEN    the bearer (a per-placement capability grant, B-1452)

  Unset endpoint or token → silent no-op (dev/test, first boot).
  `config :ops_center_runtime, OpsCenter.Runtime.MetricsPusher, interval_ms: :ignore`
  disables it.

  ## Backoff

    * **403** — OpsCenter refused the credential, typically `grant_required`:
      the project still runs on the shared fleet bearer (B-3250). Logged once,
      retried hourly; turning on capability grants makes the next push succeed.
    * **422** — OpsCenter rejected the payload; the reason is logged once per
      distinct reason (a collector bug), and pushing continues.
    * transport errors / 5xx — retried at the next interval.
  """

  use GenServer

  alias OpsCenter.Runtime.Metrics

  require Logger

  @default_interval_ms 60_000
  @default_collector_timeout_ms 5_000
  @refused_retry_ms 3_600_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    case Keyword.get(opts, :interval_ms, config(:interval_ms, @default_interval_ms)) do
      :ignore ->
        :ignore

      interval when is_integer(interval) and interval > 0 ->
        schedule(interval)
        {:ok, %{interval: interval, opts: opts, sending: nil, logged: MapSet.new()}}
    end
  end

  @impl true
  def handle_info(:tick, %{sending: nil} = state) do
    opts = state.opts
    task = Task.Supervisor.async_nolink(task_supervisor(), fn -> push_once(opts) end)
    {:noreply, %{state | sending: task.ref}}
  end

  # A push still in flight: skip this tick rather than stack requests.
  def handle_info(:tick, state) do
    schedule(state.interval)
    {:noreply, state}
  end

  def handle_info({ref, result}, %{sending: ref} = state) do
    Process.demonitor(ref, [:flush])
    {delay, state} = outcome(result, state)
    schedule(delay)
    {:noreply, %{state | sending: nil}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{sending: ref} = state) do
    Logger.warning("[metrics] push crashed: #{inspect(reason)}")
    schedule(state.interval)
    {:noreply, %{state | sending: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- outcome → next delay (logging each distinct problem once) --------------

  defp outcome(:ok, state), do: {state.interval, state}
  defp outcome(:skipped, state), do: {state.interval, state}

  defp outcome({:refused, status, body}, state) do
    state =
      log_once(state, {:refused, status}, "[metrics] OpsCenter refused the push (#{status}): #{body} — retrying hourly")

    {@refused_retry_ms, state}
  end

  defp outcome({:rejected, body}, state) do
    {state.interval, log_once(state, {:rejected, body}, "[metrics] OpsCenter rejected the payload: #{body}")}
  end

  defp outcome({:invalid, reason}, state) do
    {state.interval, log_once(state, {:invalid, reason}, "[metrics] not sent, invalid payload: #{reason}")}
  end

  defp outcome({:error, reason}, state) do
    Logger.debug("[metrics] push failed: #{inspect(reason)}")
    {state.interval, state}
  end

  defp log_once(state, key, message) do
    if MapSet.member?(state.logged, key) do
      state
    else
      Logger.warning(message)
      %{state | logged: MapSet.put(state.logged, key)}
    end
  end

  # --- one push (public for tests) ----------------------------------------------

  @doc """
  Collect, validate and send one push. Returns `:ok`, `:skipped` (no endpoint
  or token), `{:invalid, reason}`, `{:refused, status, body}`,
  `{:rejected, body}` or `{:error, reason}`.

  Options (tests): `:endpoint`, `:token`, `:collectors`, `:http` (a 3-arity
  fun `(url, headers, body) -> {:ok, status, body} | {:error, reason}`),
  `:now`, `:collector_timeout_ms`.
  """
  def push_once(opts \\ []) do
    endpoint = Keyword.get_lazy(opts, :endpoint, &endpoint/0)
    token = Keyword.get_lazy(opts, :token, fn -> System.get_env("HEARTBEAT_TOKEN") end)

    if blank?(endpoint) or blank?(token) do
      :skipped
    else
      collectors = Keyword.get_lazy(opts, :collectors, &collectors/0)
      timeout = Keyword.get(opts, :collector_timeout_ms, config(:collector_timeout_ms, @default_collector_timeout_ms))
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      payload = collectors |> collect(timeout) |> Metrics.build_payload(now)

      with :ok <- validate(payload),
           {:ok, body} <- encode(payload) do
        send_push(Keyword.get(opts, :http, &http_post/3), endpoint, token, body)
      end
    end
  end

  defp validate(payload) do
    case Metrics.validate_payload(payload) do
      :ok -> :ok
      {:error, reason} -> {:invalid, reason}
    end
  end

  defp encode(payload) do
    body = Jason.encode!(payload)

    if byte_size(body) > Metrics.limits().max_body_bytes,
      do: {:invalid, "payload is #{byte_size(body)} bytes, over the #{Metrics.limits().max_body_bytes} limit"},
      else: {:ok, body}
  end

  defp send_push(http, endpoint, token, body) do
    headers = [{"authorization", "Bearer " <> token}, {"content-type", "application/json"}]

    case http.(endpoint, headers, body) do
      {:ok, status, _} when status in 200..299 -> :ok
      {:ok, status, resp} when status in [401, 403] -> {:refused, status, short(resp)}
      {:ok, 422, resp} -> {:rejected, short(resp)}
      {:ok, status, resp} -> {:error, {:http, status, short(resp)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Run every collector in its own task under `timeout`. A collector that
  raises, exits, returns a non-list or overruns contributes nothing and one
  `opscenter_collector_errors{collector=…}` gauge.
  """
  def collect(collectors, timeout) do
    collectors
    |> Enum.map(fn mod -> {mod, Task.Supervisor.async_nolink(task_supervisor(), fn -> mod.collect() end)} end)
    |> Enum.flat_map(fn {mod, task} ->
      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, list} when is_list(list) -> list
        _ -> [%{name: "opscenter_collector_errors", kind: :gauge, value: 1, labels: %{collector: short_name(mod)}}]
      end
    end)
  end

  # Label values are capped at 128 characters; keep the module's tail, which
  # is the distinguishing part.
  defp short_name(mod) do
    name = inspect(mod)
    if String.length(name) > 128, do: String.slice(name, -128, 128), else: name
  end

  defp collectors do
    analytics = if OpsCenter.Runtime.Analytics.enabled?(), do: [OpsCenter.Runtime.Analytics.Collector], else: []
    [Metrics.BeamCollector | analytics] ++ List.wrap(Application.get_env(:ops_center_runtime, :metrics_collectors, []))
  end

  @doc false
  def endpoint do
    case System.get_env("METRICS_ENDPOINT") do
      url when is_binary(url) and url != "" -> url
      _ -> derive_endpoint(System.get_env("HEARTBEAT_ENDPOINT"))
    end
  end

  @doc false
  def derive_endpoint(nil), do: nil
  def derive_endpoint(""), do: nil

  def derive_endpoint(heartbeat) do
    if String.ends_with?(heartbeat, "/heartbeat"),
      do: String.replace_suffix(heartbeat, "/heartbeat", "/metrics")
  end

  defp http_post(url, headers, body) do
    OpsCenter.Runtime.HTTP.post(url, headers, body, connect_timeout: 2_000, timeout: 10_000)
  end

  defp short(body), do: body |> IO.iodata_to_binary() |> String.slice(0, 300)

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp task_supervisor, do: OpsCenter.Runtime.MetricsTaskSupervisor

  defp config(key, default), do: :ops_center_runtime |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
