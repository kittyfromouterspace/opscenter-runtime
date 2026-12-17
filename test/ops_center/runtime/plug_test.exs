defmodule OpsCenter.Runtime.PlugTest do
  use OpsCenter.Runtime.ConnCase, async: false

  alias OpsCenter.Runtime.Plug

  test "rejects requests when auth token is not configured" do
    conn =
      :get
      |> conn("/status")
      |> Plug.call([])

    assert conn.status == 401
    assert json_response(conn) == %{"ok" => false, "error" => "upgrade endpoint not configured"}
  end

  test "rejects requests with an invalid bearer token" do
    put_app_env(:auth_token, "secret")

    conn =
      :get
      |> conn("/status")
      |> put_req_header("authorization", "Bearer wrong")
      |> Plug.call([])

    assert conn.status == 401
    assert json_response(conn) == %{"ok" => false, "error" => "unauthorized"}
  end

  test "authorizes before parsing the body: unauthenticated junk is a 401, not a parser error" do
    put_app_env(:auth_token, "secret")

    conn =
      :post
      |> conn("/apply", "{not json")
      |> put_req_header("content-type", "application/json")
      |> Plug.call([])

    assert conn.status == 401
    assert json_response(conn) == %{"ok" => false, "error" => "unauthorized"}
  end

  test "rejects a token that differs only in length or suffix" do
    put_app_env(:auth_token, "secret")

    for bad <- ["secre", "secrets", "secret ", "Secret"] do
      conn =
        :get
        |> conn("/status")
        |> put_req_header("authorization", "Bearer " <> bad)
        |> Plug.call([])

      assert conn.status == 401, bad
    end
  end

  test "returns upgrade status for authorized requests" do
    put_app_env(:auth_token, "secret")

    conn =
      :get
      |> conn("/status")
      |> put_req_header("authorization", "Bearer secret")
      |> Plug.call([])

    assert conn.status == 200

    body = json_response(conn)
    assert body["ok"] == true
    assert body["status"]["marker_path"] == "/var/lib/ops_center_runtime/pending_beams.tar.gz"
    assert is_boolean(body["status"]["has_pending_upgrade"])
  end

  test "validates apply request body before touching upgrade logic" do
    put_app_env(:auth_token, "secret")

    conn =
      :post
      |> conn("/apply", Jason.encode!(%{}))
      |> put_req_header("authorization", "Bearer secret")
      |> put_req_header("content-type", "application/json")
      |> Plug.call([])

    assert conn.status == 400
    assert json_response(conn) == %{"ok" => false, "error" => "tarball_path is required"}
  end

  test "returns not found for unknown authorized routes" do
    put_app_env(:auth_token, "secret")

    conn =
      :get
      |> conn("/missing")
      |> put_req_header("authorization", "Bearer secret")
      |> Plug.call([])

    assert conn.status == 404
    assert json_response(conn) == %{"ok" => false, "error" => "not found"}
  end
end
