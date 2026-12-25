defmodule OpsCenter.Runtime.StageTest do
  @moduledoc "B-26: OPS_CENTER_STAGE becomes a TEST banner, tab title and mail subject."
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias OpsCenter.Runtime.Stage
  alias OpsCenter.Runtime.StagePlug

  setup do
    saved = for v <- ~w(OPS_CENTER_STAGE OPS_CENTER_TEST_DATA), into: %{}, do: {v, System.get_env(v)}

    on_exit(fn ->
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    System.delete_env("OPS_CENTER_TEST_DATA")
    :ok
  end

  defp stage(v), do: if(v, do: System.put_env("OPS_CENTER_STAGE", v), else: System.delete_env("OPS_CENTER_STAGE"))

  test "test unless the stage is exactly production" do
    for {v, test?} <- [{nil, true}, {"test", true}, {"", true}, {"staging", true}, {"production", false}] do
      stage(v)
      assert Stage.test?() == test?, "stage #{inspect(v)}"
    end
  end

  test "the banner only claims masked data when the operator said so" do
    stage("test")
    assert Stage.banner_text() == "TEST"
    System.put_env("OPS_CENTER_TEST_DATA", "masked")
    assert Stage.banner_text() == "TEST: dati non reali / not real data"
  end

  test "the banner goes right after <body ...> and the title gets [TEST] once" do
    stage("test")
    html = ~s(<html><head><title>Shop</title></head><body class="x">hi</body></html>)
    out = Stage.inject(html)

    assert out =~ ~r{<body class="x"><div id="opscenter-stage-banner" role="status"[^>]*>TEST</div>hi}
    assert out =~ "<title>[TEST] Shop</title>"
    assert Stage.inject(out) == out
  end

  test "no body tag, or production, leaves the page alone" do
    stage("test")
    assert Stage.inject("partial <div>") == "partial <div>"
    stage("production")
    html = "<html><head><title>Shop</title></head><body>hi</body></html>"
    assert Stage.inject(html) == html
  end

  test "mail subjects get [TEST] once, and not in production" do
    stage("test")
    assert Stage.subject("Welcome") == "[TEST] Welcome"
    assert Stage.subject("[TEST] Welcome") == "[TEST] Welcome"
    stage("production")
    assert Stage.subject("Welcome") == "Welcome"
  end

  test "the plug rewrites HTML responses only" do
    stage("test")
    opts = StagePlug.init([])

    html =
      :get
      |> conn("/")
      |> StagePlug.call(opts)
      |> put_resp_content_type("text/html")
      |> send_resp(200, "<html><head><title>A</title></head><body>x</body></html>")

    assert html.resp_body =~ "opscenter-stage-banner"
    assert html.resp_body =~ "[TEST] A"

    json =
      :get
      |> conn("/")
      |> StagePlug.call(opts)
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"body":"<body>"}))

    assert json.resp_body == ~s({"body":"<body>"})

    gz =
      :get
      |> conn("/")
      |> StagePlug.call(opts)
      |> put_resp_content_type("text/html")
      |> put_resp_header("content-encoding", "gzip")
      |> send_resp(200, "<body>binary</body>")

    assert gz.resp_body == "<body>binary</body>"
  end
end
