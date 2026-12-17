defmodule OpsCenter.Runtime.Plug do
  @moduledoc """
  Plug router providing an HTTP endpoint for triggering hot code upgrades.

  Mount this in your application's endpoint or router:

      forward "/runtime-upgrade", OpsCenter.Runtime.Plug

  Configuration (via application env):

      config :ops_center_runtime,
        auth_token: "secret-token",
        release_lib: "/opt/app/lib",
        pubsub: MyApp.PubSub,
        otp_app: :my_app

  The auth_token can also be set via the UPGRADE_AUTH_TOKEN environment variable.
  """

  use Plug.Router

  alias OpsCenter.Runtime.Upgrader

  require Logger

  plug(:match)
  # Authorize BEFORE parsing: an unauthenticated caller must not reach the
  # JSON decoder (or make the endpoint read a large body).
  plug(:authorize)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    length: 64_000
  )

  plug(:dispatch)

  post "/apply" do
    tarball_path = conn.body_params["tarball_path"]
    version = conn.body_params["version"] || "unknown"

    Logger.info("[OpsCenter.Runtime.Plug] Upgrade request: version=#{version} tarball=#{tarball_path}")

    if is_nil(tarball_path) or tarball_path == "" do
      json(conn, 400, %{ok: false, error: "tarball_path is required"})
    else
      if File.exists?(tarball_path) do
        opts = upgrade_opts()

        case Upgrader.hot_upgrade(tarball_path, opts) do
          {:ok, result} ->
            json(conn, 200, %{
              ok: true,
              version: version,
              modules_reloaded: result.modules_reloaded,
              processes_suspended: result.processes_suspended,
              processes_upgraded: result.processes_upgraded,
              processes_failed: result.processes_failed,
              static_assets_copied: result.static_assets_copied,
              duration_ms: result.duration_ms
            })

          {:error, reason} ->
            json(conn, 500, %{ok: false, error: inspect(reason)})
        end
      else
        json(conn, 400, %{ok: false, error: "tarball not found at #{tarball_path}"})
      end
    end
  end

  get "/status" do
    status = Upgrader.status()
    json(conn, 200, %{ok: true, status: status})
  end

  match _ do
    json(conn, 404, %{ok: false, error: "not found"})
  end

  # --- Auth ---

  defp authorize(conn, _opts) do
    expected = auth_token()

    if is_nil(expected) or expected == "" do
      Logger.warning("[OpsCenter.Runtime.Plug] No auth_token configured, rejecting request")
      conn |> json(401, %{ok: false, error: "upgrade endpoint not configured"}) |> halt()
    else
      with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
           true <- Plug.Crypto.secure_compare(token, expected) do
        conn
      else
        _ -> conn |> json(401, %{ok: false, error: "unauthorized"}) |> halt()
      end
    end
  end

  # --- Helpers ---

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp auth_token do
    Application.get_env(:ops_center_runtime, :auth_token) ||
      System.get_env("UPGRADE_AUTH_TOKEN")
  end

  defp upgrade_opts do
    [
      release_lib: Application.get_env(:ops_center_runtime, :release_lib, "/opt/app/lib"),
      pubsub: Application.get_env(:ops_center_runtime, :pubsub),
      otp_app: Application.get_env(:ops_center_runtime, :otp_app)
    ]
  end
end
