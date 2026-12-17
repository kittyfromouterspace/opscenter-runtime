defmodule OpsCenter.Runtime.HealthPlugTest do
  use OpsCenter.Runtime.ConnCase, async: false

  alias OpsCenter.Runtime.HealthCheck
  alias OpsCenter.Runtime.HealthPlug

  defmodule PassingCheck do
    @moduledoc false
    @behaviour HealthCheck

    @impl true
    def check, do: :ok

    @impl true
    def name, do: "passing"
  end

  defmodule FailingCheck do
    @moduledoc false
    @behaviour HealthCheck

    @impl true
    def check, do: {:error, "database unavailable"}

    @impl true
    def name, do: "database"
  end

  test "serves default health response at /health" do
    conn =
      :get
      |> conn("/health")
      |> HealthPlug.call([])

    assert conn.halted
    assert conn.status == 200
    assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]

    body = json_response(conn)
    assert body["status"] == "ok"
    assert body["app"]["node"] == to_string(node())
    assert is_integer(body["vm"]["uptime_seconds"])
    assert is_integer(body["vm"]["process_count"])
    assert body["cluster"]["self"] == to_string(node())
  end

  test "leaves non-health requests untouched" do
    conn =
      :get
      |> conn("/not-health")
      |> HealthPlug.call([])

    refute conn.halted
    assert conn.status == nil
    assert conn.resp_body == nil
  end

  test "keeps custom check failures informational by default" do
    put_app_env(:health_checks, [PassingCheck, FailingCheck])

    conn =
      :get
      |> conn("/health")
      |> HealthPlug.call([])

    assert conn.status == 200

    body = json_response(conn)
    assert body["status"] == "ok"
    assert body["checks"]["passing"] == %{"status" => "ok"}
    assert body["checks"]["database"] == %{"status" => "error", "message" => "database unavailable"}
  end

  test "strict mode turns custom check failures into degraded health" do
    put_app_env(:health_checks, [FailingCheck])
    put_app_env(:custom_checks_mode, :strict)

    conn =
      :get
      |> conn("/health")
      |> HealthPlug.call([])

    assert conn.status == 503

    body = json_response(conn)
    assert body["status"] == "degraded"
    assert body["checks"]["database"]["status"] == "error"
  end

  test "honors configured health path" do
    put_app_env(:health_path, "/internal/live")

    ignored_conn =
      :get
      |> conn("/health")
      |> HealthPlug.call([])

    handled_conn =
      :get
      |> conn("/internal/live")
      |> HealthPlug.call([])

    refute ignored_conn.halted
    assert handled_conn.halted
    assert handled_conn.status == 200
  end
end
