defmodule OpsCenter.Runtime.PlugTest do
  use OpsCenter.Runtime.ConnCase, async: false

  alias OpsCenter.Runtime.Plug

  setup do
    put_app_env(:upgrade_enabled, true)
    :ok
  end

  describe "upgrade_enabled" do
    test "404s every route when not enabled, even with a valid token" do
      Application.delete_env(:ops_center_runtime, :upgrade_enabled)
      put_app_env(:auth_token, "secret")

      for {method, path} <- [{:get, "/status"}, {:post, "/apply"}] do
        conn =
          method
          |> conn(path)
          |> put_req_header("authorization", "Bearer secret")
          |> Plug.call([])

        assert conn.status == 404, path
        assert json_response(conn) == %{"ok" => false, "error" => "not found"}
      end
    end

    test "404s when explicitly disabled" do
      put_app_env(:upgrade_enabled, false)
      put_app_env(:auth_token, "secret")

      conn =
        :get
        |> conn("/status")
        |> put_req_header("authorization", "Bearer secret")
        |> Plug.call([])

      assert conn.status == 404
    end
  end

  describe "previous token" do
    defp status_with(token) do
      :get
      |> conn("/status")
      |> put_req_header("authorization", "Bearer " <> token)
      |> Plug.call([])
    end

    test "accepts the previous token alongside the current one while it is set" do
      put_app_env(:auth_token, "current")
      put_app_env(:auth_token_previous, "previous")

      assert status_with("current").status == 200
      assert status_with("previous").status == 200
      assert status_with("other").status == 401
    end

    test "reads the previous token from UPGRADE_AUTH_TOKEN_PREVIOUS" do
      put_app_env(:auth_token, "current")
      System.put_env("UPGRADE_AUTH_TOKEN_PREVIOUS", "previous-env")
      on_exit(fn -> System.delete_env("UPGRADE_AUTH_TOKEN_PREVIOUS") end)

      assert status_with("previous-env").status == 200
    end

    test "an empty previous token accepts nothing extra" do
      put_app_env(:auth_token, "current")
      put_app_env(:auth_token_previous, "")

      assert status_with("").status == 401
      assert status_with("current").status == 200
    end

    test "a previous token alone does not configure the endpoint" do
      put_app_env(:auth_token_previous, "previous")

      conn = status_with("previous")
      assert conn.status == 401
      assert json_response(conn)["error"] == "upgrade endpoint not configured"
    end
  end

  describe "tarball_path confinement" do
    setup do
      root = Path.join(System.tmp_dir!(), "ocr-plug-#{System.unique_integer([:positive])}")
      upgrade_dir = Path.join(root, "upgrades")
      outside = Path.join(root, "outside")
      File.mkdir_p!(upgrade_dir)
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(root) end)

      put_app_env(:auth_token, "secret")
      put_app_env(:upgrade_dir, upgrade_dir)

      %{upgrade_dir: upgrade_dir, outside: outside}
    end

    defp apply_with(path) do
      :post
      |> conn("/apply", Jason.encode!(%{"tarball_path" => path}))
      |> put_req_header("authorization", "Bearer secret")
      |> put_req_header("content-type", "application/json")
      |> Plug.call([])
    end

    defp refused?(conn) do
      conn.status == 400 and
        json_response(conn)["error"] == "tarball_path must be a .tar.gz file inside the upgrade directory"
    end

    test "refuses a path outside the upgrade directory", %{outside: outside} do
      path = Path.join(outside, "beams.tar.gz")
      File.write!(path, "x")
      assert refused?(apply_with(path))
    end

    test "refuses a .. escape", %{upgrade_dir: dir, outside: outside} do
      File.write!(Path.join(outside, "beams.tar.gz"), "x")
      assert refused?(apply_with(Path.join(dir, "../outside/beams.tar.gz")))
    end

    test "refuses a relative path", %{outside: _} do
      assert refused?(apply_with("beams.tar.gz"))
    end

    test "refuses a sibling directory sharing the prefix", %{upgrade_dir: dir} do
      sibling = dir <> "-evil"
      File.mkdir_p!(sibling)
      File.write!(Path.join(sibling, "beams.tar.gz"), "x")
      assert refused?(apply_with(Path.join(sibling, "beams.tar.gz")))
    end

    test "refuses a file without the .tar.gz extension", %{upgrade_dir: dir} do
      path = Path.join(dir, "beams.tar")
      File.write!(path, "x")
      assert refused?(apply_with(path))
    end

    test "refuses a symlinked file pointing outside", %{upgrade_dir: dir, outside: outside} do
      target = Path.join(outside, "beams.tar.gz")
      File.write!(target, "x")
      link = Path.join(dir, "beams.tar.gz")
      File.ln_s!(target, link)
      assert refused?(apply_with(link))
    end

    test "refuses a file under a symlinked directory pointing outside",
         %{upgrade_dir: dir, outside: outside} do
      File.write!(Path.join(outside, "beams.tar.gz"), "x")
      File.ln_s!(outside, Path.join(dir, "sub"))
      assert refused?(apply_with(Path.join(dir, "sub/beams.tar.gz")))
    end

    test "accepts a path inside the upgrade directory", %{upgrade_dir: dir} do
      conn = apply_with(Path.join(dir, "missing.tar.gz"))
      assert conn.status == 400
      assert json_response(conn)["error"] =~ "tarball not found"
    end
  end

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
