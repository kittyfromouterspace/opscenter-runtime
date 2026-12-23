defmodule OpsCenter.Runtime.Plug do
  @moduledoc """
  Plug router providing an HTTP endpoint for triggering hot code upgrades.

  **Off by default.** Every request answers 404 unless the endpoint is
  enabled explicitly with `upgrade_enabled: true`. Mounting the plug alone
  exposes nothing:

      forward "/runtime-upgrade", OpsCenter.Runtime.Plug

  Configuration (via application env):

      config :ops_center_runtime,
        upgrade_enabled: true,
        auth_token: "secret-token",
        auth_token_previous: nil,
        upgrade_dir: "/var/lib/ops_center_runtime/upgrades",
        release_lib: "/opt/app/lib",
        pubsub: MyApp.PubSub,
        otp_app: :my_app

  * `auth_token` (or `UPGRADE_AUTH_TOKEN`) is the bearer. Without it every
    request is refused.
  * `auth_token_previous` (or `UPGRADE_AUTH_TOKEN_PREVIOUS`) is accepted
    alongside `auth_token` while it is set, so the token can be rotated
    without a window where callers are refused. Unset or empty accepts
    nothing extra.
  * `upgrade_dir` confines `POST /apply`: `tarball_path` must be a
    `.tar.gz` file inside it after `..` and symlinks are resolved;
    anything else answers 400.
  """

  use Plug.Router

  alias OpsCenter.Runtime.Upgrader

  require Logger

  plug(:match)
  # Disabled means the route does not admit to existing: 404 before auth.
  plug(:require_enabled)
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

    confined = confine_tarball_path(tarball_path)

    cond do
      is_nil(tarball_path) or tarball_path == "" ->
        json(conn, 400, %{ok: false, error: "tarball_path is required"})

      confined == :error ->
        json(conn, 400, %{
          ok: false,
          error: "tarball_path must be a .tar.gz file inside the upgrade directory"
        })

      File.exists?(elem(confined, 1)) ->
        opts = upgrade_opts()

        # The resolved path, not the request's: a link swapped in after the
        # check cannot redirect the upgrade.
        case Upgrader.hot_upgrade(elem(confined, 1), opts) do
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

      true ->
        json(conn, 400, %{ok: false, error: "tarball not found at #{tarball_path}"})
    end
  end

  get "/status" do
    status = Upgrader.status()
    json(conn, 200, %{ok: true, status: status})
  end

  match _ do
    json(conn, 404, %{ok: false, error: "not found"})
  end

  # --- Enable gate ---

  defp require_enabled(conn, _opts) do
    if Application.get_env(:ops_center_runtime, :upgrade_enabled, false) == true do
      conn
    else
      conn |> json(404, %{ok: false, error: "not found"}) |> halt()
    end
  end

  # --- Auth ---

  defp authorize(conn, _opts) do
    expected = auth_token()

    if blank?(expected) do
      Logger.warning("[OpsCenter.Runtime.Plug] No auth_token configured, rejecting request")
      conn |> json(401, %{ok: false, error: "upgrade endpoint not configured"}) |> halt()
    else
      accepted = Enum.reject([expected, auth_token_previous()], &blank?/1)

      with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
           true <- token_matches?(token, accepted) do
        conn
      else
        _ -> conn |> json(401, %{ok: false, error: "unauthorized"}) |> halt()
      end
    end
  end

  # Compare against every accepted token (no early exit), so the response
  # time does not reveal which one matched.
  defp token_matches?(token, accepted) do
    accepted
    |> Enum.map(&Plug.Crypto.secure_compare(token, &1))
    |> Enum.any?()
  end

  defp blank?(value), do: is_nil(value) or value == ""

  # --- Tarball confinement ---

  @max_symlink_hops 40

  defp confine_tarball_path(path) when is_binary(path) do
    with true <- Path.type(path) == :absolute,
         true <- String.ends_with?(path, ".tar.gz"),
         {:ok, real_dir} <- real_path(upgrade_dir()),
         {:ok, real_file} <- real_path(path),
         true <- String.starts_with?(real_file, real_dir <> "/"),
         true <- String.ends_with?(real_file, ".tar.gz") do
      {:ok, real_file}
    else
      _ -> :error
    end
  end

  defp confine_tarball_path(_path), do: :error

  # Path.expand/1 collapses `..` but leaves symlinks alone, so resolve every
  # component: a link inside the upgrade directory must not lead outside it.
  defp real_path(path), do: resolve(Path.split(Path.expand(path)), "/", 0)

  defp resolve(_parts, _acc, hops) when hops > @max_symlink_hops, do: :error
  defp resolve([], acc, _hops), do: {:ok, acc}
  defp resolve(["/" | rest], _acc, hops), do: resolve(rest, "/", hops)

  defp resolve([part | rest], acc, hops) do
    candidate = Path.join(acc, part)

    case :file.read_link_all(String.to_charlist(candidate)) do
      {:ok, target} ->
        target = target |> IO.chardata_to_string() |> Path.expand(acc)
        resolve(Path.split(target) ++ rest, "/", hops + 1)

      {:error, _not_a_link} ->
        resolve(rest, candidate, hops)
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

  defp auth_token_previous do
    Application.get_env(:ops_center_runtime, :auth_token_previous) ||
      System.get_env("UPGRADE_AUTH_TOKEN_PREVIOUS")
  end

  defp upgrade_dir do
    Application.get_env(:ops_center_runtime, :upgrade_dir, "/var/lib/ops_center_runtime/upgrades")
  end

  defp upgrade_opts do
    [
      release_lib: Application.get_env(:ops_center_runtime, :release_lib, "/opt/app/lib"),
      pubsub: Application.get_env(:ops_center_runtime, :pubsub),
      otp_app: Application.get_env(:ops_center_runtime, :otp_app)
    ]
  end
end
