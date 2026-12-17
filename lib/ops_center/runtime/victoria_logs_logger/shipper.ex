defmodule OpsCenter.Runtime.VictoriaLogsLogger.Shipper do
  @moduledoc """
  Batches `OpsCenter.Runtime.VictoriaLogsLogger` entries and POSTs them to the host's
  VictoriaLogs HTTP ingest (`/insert/jsonline`) via `:httpc` (stdlib — no Req/Finch
  dep, matching `HeartbeatSender`/`Secrets`).

  Flushes at 100 entries or every 1 s, whichever first. The actual POST runs in a
  detached task so the GenServer never blocks. Silently drops on any error or when
  no VictoriaLogs target can be resolved (best-effort, like the syslog path).

  **Idle liveness line (2026-10-08).** When nothing has been shipped for
  `idle_ms` (default 5 min) the Shipper sends one `[log-shipper] idle` line of
  its own. ops-center's LogShippingSilent rule reads "no lines in 30 min" as a
  broken shipping path, but an idle service (build_agent between builds) is
  silent by design — so the rule fired on a healthy, quiet build_agent three
  times in four days (B-1751/B-1793) and every investigation started from
  "shipping is wedged". With the beat, silence means the path is down. A busy
  service never emits it; an idle one adds at most 12 lines an hour.
  Configure with `config :ops_center_runtime, OpsCenter.Runtime.VictoriaLogsLogger,
  idle_beat_ms: 300_000` (`:off` disables).
  """
  use GenServer

  alias OpsCenter.Runtime.VictoriaLogsLogger

  @max_batch 100
  @flush_ms 1_000
  @default_port 9428
  @default_idle_beat_ms 300_000

  # Client API

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Buffer one entry for shipping. Never raises; drops if the Shipper is down."
  @spec push(map()) :: :ok
  def push(entry) when is_map(entry) do
    GenServer.cast(__MODULE__, {:push, entry})
  catch
    :exit, _ -> :ok
  end

  # Server

  @impl true
  def init(_opts) do
    schedule_flush()
    {:ok, %{buffer: [], count: 0, url: ingest_url(), last_shipped: now_ms()}}
  end

  @impl true
  def handle_cast({:push, entry}, %{buffer: buffer, count: count} = state) do
    # Accumulate newest-first (O(1) prepend); reverse to chronological on flush.
    new_buffer = [entry | buffer]

    if count + 1 >= @max_batch do
      flush(Enum.reverse(new_buffer), state.url)
      {:noreply, %{state | buffer: [], count: 0, last_shipped: now_ms()}}
    else
      {:noreply, %{state | buffer: new_buffer, count: count + 1}}
    end
  end

  @impl true
  def handle_info(:flush, %{buffer: []} = state) do
    schedule_flush()

    if idle_beat?(state, now_ms()) do
      flush([liveness_entry()], state.url)
      {:noreply, %{state | last_shipped: now_ms()}}
    else
      {:noreply, state}
    end
  end

  def handle_info(:flush, %{buffer: buffer} = state) do
    flush(Enum.reverse(buffer), state.url)
    schedule_flush()
    {:noreply, %{state | buffer: [], count: 0, last_shipped: now_ms()}}
  end

  @doc false
  # Pure: is it time for an idle liveness line? Never without a target, never
  # when disabled, and only after `idle_beat_ms` with nothing shipped.
  def idle_beat?(%{url: nil}, _now), do: false

  def idle_beat?(%{last_shipped: last}, now) do
    case idle_beat_ms() do
      ms when is_integer(ms) and ms > 0 -> now - last >= ms
      _ -> false
    end
  end

  @doc false
  # The beat goes through the same entry builder as every log line, so it
  # carries the service / host / artifact fields the rule groups by.
  def liveness_entry do
    %{
      level: :info,
      msg: {:string, "[log-shipper] idle — shipping path alive"},
      meta: %{}
    }
    |> VictoriaLogsLogger.build_entry()
    |> Map.put("component", "log_shipper")
  end

  defp idle_beat_ms do
    :ops_center_runtime
    |> Application.get_env(VictoriaLogsLogger, [])
    |> Keyword.get(:idle_beat_ms, @default_idle_beat_ms)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp schedule_flush, do: Process.send_after(self(), :flush, @flush_ms)

  defp flush([], _url), do: :ok
  defp flush(_entries, nil), do: :ok

  defp flush(entries, url) do
    body = Enum.map_join(entries, "\n", &Jason.encode!/1)

    Task.start(fn -> post(url, body) end)
    :ok
  end

  defp post(url, body) do
    :application.ensure_all_started(:ssl)
    :application.ensure_all_started(:inets)

    request =
      {String.to_charlist(url), [{~c"content-type", ~c"application/stream+json"}], ~c"application/stream+json", body}

    # No credential is sent, so plain http stays allowed; https verifies the peer.
    http_opts = OpsCenter.Runtime.HTTP.http_options(url, connect_timeout: 2_000, timeout: 5_000)
    :httpc.request(:post, request, http_opts, [])
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc false
  def ingest_url do
    case target_host() do
      nil -> nil
      host -> "http://#{host}:#{port()}/insert/jsonline"
    end
  end

  defp target_host do
    config = Application.get_env(:ops_center_runtime, VictoriaLogsLogger, [])

    Keyword.get(config, :host) ||
      System.get_env("VICTORIALOGS_HOST") ||
      System.get_env("SYSLOG_HOST") ||
      route_gateway()
  end

  defp port do
    config = Application.get_env(:ops_center_runtime, VictoriaLogsLogger, [])
    Keyword.get(config, :port, @default_port)
  end

  # The VM's default-route gateway = the fc-bridge IP = the host running VL.
  # Reuses SyslogLogger's parser (the same place the syslog path finds the host).
  defp route_gateway do
    case File.read("/proc/net/route") do
      {:ok, content} -> OpsCenter.Runtime.SyslogLogger.route_gateway(content)
      _ -> nil
    end
  rescue
    _ -> nil
  end
end
