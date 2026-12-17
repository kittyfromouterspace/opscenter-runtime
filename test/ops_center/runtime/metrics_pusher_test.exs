defmodule OpsCenter.Runtime.MetricsPusherTest do
  @moduledoc "B-3253: collectors are isolated, pushes are validated, auth goes in the header."

  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.Metrics.Collector
  alias OpsCenter.Runtime.MetricsPusher

  defmodule GoodCollector do
    @moduledoc false
    @behaviour Collector

    def collect, do: [%{name: "users_total", kind: :gauge, value: 42}]
  end

  defmodule RaisingCollector do
    @moduledoc false
    @behaviour Collector

    def collect, do: raise("boom")
  end

  defmodule SlowCollector do
    @moduledoc false
    @behaviour Collector

    def collect, do: Process.sleep(5_000) && []
  end

  defmodule NotAListCollector do
    @moduledoc false
    @behaviour Collector

    def collect, do: :oops
  end

  defmodule InvalidCollector do
    @moduledoc false
    @behaviour Collector

    def collect, do: [%{name: "Bad Name", kind: :gauge, value: 1}]
  end

  defp recorder(status, body \\ "") do
    test_pid = self()

    fn url, headers, req_body ->
      send(test_pid, {:pushed, url, headers, req_body})
      {:ok, status, body}
    end
  end

  defp push(collectors, http, extra \\ []) do
    MetricsPusher.push_once(
      Keyword.merge(
        [
          endpoint: "https://ops.example/api/internal/metrics",
          token: "grant-token",
          collectors: collectors,
          http: http,
          now: ~U[2026-11-29 13:00:00Z],
          collector_timeout_ms: 200
        ],
        extra
      )
    )
  end

  test "pushes the collected metrics with the bearer in the header and nothing identifying in the body" do
    assert :ok = push([GoodCollector], recorder(202))

    assert_received {:pushed, "https://ops.example/api/internal/metrics", headers, body}
    assert {"authorization", "Bearer grant-token"} in headers

    decoded = Jason.decode!(body)
    assert decoded["v"] == 1
    assert [%{"name" => "users_total", "value" => 42}] = decoded["metrics"]
    # Identity comes from the grant on the OpsCenter side, never the payload.
    refute Map.has_key?(decoded, "project_slug")
    refute body =~ "grant-token"
  end

  test "a raising, slow or malformed collector is skipped and counted; the others still push" do
    started = System.monotonic_time(:millisecond)
    assert :ok = push([RaisingCollector, SlowCollector, NotAListCollector, GoodCollector], recorder(202))
    assert System.monotonic_time(:millisecond) - started < 2_000

    assert_received {:pushed, _, _, body}
    metrics = Jason.decode!(body)["metrics"]

    assert %{"value" => 42} = Enum.find(metrics, &(&1["name"] == "users_total"))

    failed = for %{"name" => "opscenter_collector_errors", "labels" => %{"collector" => c}} <- metrics, do: c
    assert Enum.sort(failed) == Enum.sort(Enum.map([RaisingCollector, SlowCollector, NotAListCollector], &inspect/1))
  end

  test "an invalid payload is not sent" do
    assert {:invalid, reason} = push([InvalidCollector], recorder(202))
    assert reason =~ "name must match"
    refute_received {:pushed, _, _, _}
  end

  test "403 from OpsCenter (project not on capability grants) is :refused" do
    assert {:refused, 403, "grant_required"} = push([GoodCollector], recorder(403, "grant_required"))
  end

  test "422 is :rejected with OpsCenter's reason" do
    assert {:rejected, "metric 0: bad"} = push([GoodCollector], recorder(422, "metric 0: bad"))
  end

  test "no endpoint or no token is a silent :skipped" do
    assert :skipped = push([GoodCollector], recorder(202), endpoint: nil)
    assert :skipped = push([GoodCollector], recorder(202), token: "")
    refute_received {:pushed, _, _, _}
  end

  test "the endpoint derives from HEARTBEAT_ENDPOINT" do
    assert MetricsPusher.derive_endpoint("https://ops-center.example.org/api/internal/heartbeat") ==
             "https://ops-center.example.org/api/internal/metrics"

    assert MetricsPusher.derive_endpoint("https://elsewhere/hb") == nil
    assert MetricsPusher.derive_endpoint(nil) == nil
  end

  test "interval :ignore disables the pusher" do
    assert :ignore = MetricsPusher.init(interval_ms: :ignore)
  end
end
