defmodule OpsCenter.Runtime.MetricsPlugTest do
  use OpsCenter.Runtime.ConnCase, async: false

  alias OpsCenter.Runtime.MetricsPlug

  setup do
    table = :ops_center_runtime_metrics

    if :ets.whereis(table) == :undefined do
      MetricsPlug.attach_telemetry()
    else
      :ets.delete_all_objects(table)
    end

    :ok
  end

  # B-3251: until 2026-11-29 this plug answered the internet from every app
  # that mounted it on its public endpoint.
  describe "private by default" do
    test "mounted without opt-in, /metrics passes through untouched (serves nothing)" do
      conn = :get |> conn("/metrics") |> MetricsPlug.call([])

      refute conn.halted
      assert conn.status == nil
    end

    test "opted in, an internet source gets a 404, not the metrics" do
      conn =
        :get
        |> conn("/metrics")
        |> Map.put(:remote_ip, {203, 0, 113, 7})
        |> MetricsPlug.call(public_metrics: true)

      assert conn.halted
      assert conn.status == 404
      refute conn.resp_body =~ "beam_vm"
    end

    test "opted in, a fleet-internal source is served" do
      for ip <- [{10, 10, 1, 170}, {192, 168, 104, 1}, {172, 20, 0, 1}, {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 0x6801}] do
        conn =
          :get
          |> conn("/metrics")
          |> Map.put(:remote_ip, ip)
          |> MetricsPlug.call(public_metrics: true)

        assert conn.status == 200, inspect(ip)
      end
    end

    test "the source check never touches any other path (the 2026-08-30 whole-site 404)" do
      conn =
        :get
        |> conn("/")
        |> Map.put(:remote_ip, {203, 0, 113, 7})
        |> MetricsPlug.call(public_metrics: true)

      refute conn.halted
      assert conn.status == nil
    end

    test "the app-level config enables it too" do
      Application.put_env(:ops_center_runtime, :public_metrics, true)
      on_exit(fn -> Application.delete_env(:ops_center_runtime, :public_metrics) end)

      assert %{status: 200} = :get |> conn("/metrics") |> MetricsPlug.call([])
    end
  end

  test "serves Prometheus metrics at /metrics" do
    conn =
      :get
      |> conn("/metrics")
      |> MetricsPlug.call(public_metrics: true)

    assert conn.halted
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["text/plain; version=0.0.4; charset=utf-8"]

    assert conn.resp_body =~ "# HELP beam_vm_memory_bytes"
    assert conn.resp_body =~ "beam_vm_process_count "
    assert conn.resp_body =~ "app_info{"
    assert conn.resp_body =~ ~s(ops_center_runtime_upgrades_total{result="success"} 0)
  end

  test "renders upgrade telemetry counters" do
    MetricsPlug.handle_telemetry_event(
      [:ops_center_runtime, :upgrade, :stop],
      %{duration: System.convert_time_unit(123, :millisecond, :native), modules_reloaded: 4},
      %{},
      nil
    )

    MetricsPlug.handle_telemetry_event([:ops_center_runtime, :upgrade, :exception], %{}, %{}, nil)

    conn =
      :get
      |> conn("/metrics")
      |> MetricsPlug.call(public_metrics: true)

    assert conn.resp_body =~ ~s(ops_center_runtime_upgrades_total{result="success"} 1)
    assert conn.resp_body =~ ~s(ops_center_runtime_upgrades_total{result="failure"} 1)
    assert conn.resp_body =~ "ops_center_runtime_upgrade_duration_ms 123"
    assert conn.resp_body =~ "ops_center_runtime_modules_reloaded_total 4"
  end

  test "leaves non-metrics requests untouched" do
    conn =
      :get
      |> conn("/not-metrics")
      |> MetricsPlug.call([])

    refute conn.halted
    assert conn.status == nil
    assert conn.resp_body == nil
  end

  test "honors configured metrics path" do
    put_app_env(:metrics_path, "/internal/metrics")

    ignored_conn =
      :get
      |> conn("/metrics")
      |> MetricsPlug.call(public_metrics: true)

    handled_conn =
      :get
      |> conn("/internal/metrics")
      |> MetricsPlug.call(public_metrics: true)

    refute ignored_conn.halted
    assert handled_conn.halted
    assert handled_conn.status == 200
  end
end
