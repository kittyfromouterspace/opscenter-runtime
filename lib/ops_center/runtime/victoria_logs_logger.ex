defmodule OpsCenter.Runtime.VictoriaLogsLogger do
  @moduledoc """
  Erlang `:logger` handler that ships application logs **directly** to the host's
  VictoriaLogs HTTP ingest (unified-logging epic, B-313 option b), bypassing the
  UDP→rsyslog hop that `OpsCenter.Runtime.SyslogLogger` uses.

  Each VM reaches its host's VictoriaLogs at the default-route gateway (the
  fc-bridge IP) on `:9428` — the host firewall already allows `:9428` from the
  fc-bridge subnet, so no infra change is needed and ingest stays host-local.

  Why direct JSON instead of syslog: it gives real **queryable fields** —
  `service` (the project slug, unifying the old `app_name`/`service` split),
  `environment` / `env_pair` (B-64: from `OPS_CENTER_ENVIRONMENT` /
  `OPS_CENTER_ENV_PAIR`, set by OpsCenter for test projects and linked pairs),
  `artifact_hash` (the deploy correlation key, from `Logger.metadata[:artifact_hash]`
  or the `ARTIFACT_HASH`/`RELEASE_NODE` env), `component`, `level` — instead of
  metadata stuffed into the message text where the rsyslog template drops it.

  The handler callback only casts to the companion `Shipper` GenServer (which
  batches + flushes), so it never blocks the caller. Fully best-effort: if VL is
  unreachable the logs are dropped, never affecting the app.

  ## Config

      config :ops_center_runtime, OpsCenter.Runtime.VictoriaLogsLogger,
        host: "10.0.0.1",        # optional; default = VM route gateway (the host)
        port: 9428,               # optional; VictoriaLogs HTTP ingest
        service: "my_app",        # optional; default = otp_app / RELEASE_NAME
        level: :info              # optional; minimum level to ship
  """

  @behaviour :logger_handler

  alias OpsCenter.Runtime.VictoriaLogsLogger.Shipper

  @levels [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]

  @impl :logger_handler
  def adding_handler(config), do: {:ok, config}

  @impl :logger_handler
  def removing_handler(_config), do: :ok

  @impl :logger_handler
  def changing_config(_set_or_update, _old_config, new_config), do: {:ok, new_config}

  @impl :logger_handler
  def log(%{level: level} = event, _config) do
    if level_enabled?(level) do
      event |> build_entry() |> Shipper.push()
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc """
  Build the VictoriaLogs entry map for a `:logger` event. Pure — exposed for tests.
  Nil-valued keys are dropped so VL doesn't index empty fields.
  """
  @spec build_entry(map()) :: map()
  def build_entry(event) do
    meta = Map.get(event, :meta, %{})

    drop_nils(%{
      "_msg" => extract_message(event.msg),
      "_time" => timestamp_iso8601(meta[:time]),
      "level" => to_string(event.level),
      "service" => service(),
      "host" => System.get_env("RELEASE_NODE") || to_string(node()),
      "source" => "app",
      "component" => component(meta),
      "artifact_hash" => artifact_hash(meta),
      "environment" => env_value("OPS_CENTER_ENVIRONMENT"),
      "env_pair" => env_value("OPS_CENTER_ENV_PAIR"),
      "request_id" => meta[:request_id],
      "module" => module(meta[:mfa])
    })
  end

  # --- field helpers -------------------------------------------------------

  # B-64: OpsCenter exports OPS_CENTER_ENVIRONMENT (test | live) and, for a
  # linked test/live pair, OPS_CENTER_ENV_PAIR (the live project's slug).
  # Unset or empty: the key is left out (drop_nils).
  defp env_value(name) do
    case System.get_env(name) do
      v when is_binary(v) -> v |> String.trim() |> nilify()
      _ -> nil
    end
  end

  defp component(meta) do
    case meta[:component] do
      nil -> "app"
      c -> to_string(c)
    end
  end

  # The deploy correlation key. Prefer an explicit per-line override
  # (`Logger.metadata(artifact_hash: ...)`, used by ops_center's reconciler to tag
  # a line with the hash of the deploy it's acting on), then the VM's own hash
  # from `ARTIFACT_HASH`, then derive it from `RELEASE_NODE` (`<slug>_<hash>@ip`).
  defp artifact_hash(meta) do
    short_hash(
      nilify(meta[:artifact_hash]) || "ARTIFACT_HASH" |> System.get_env() |> nilify() || hash_from_release_node()
    )
  end

  # Normalise to the fleet-standard 12-char short hash so the app-side key matches
  # the fusebox/serial/migrate side (VM name suffix is 12 chars; ops_center uses
  # short/12). Without this, ARTIFACT_HASH (full 64) wouldn't cross-match a single
  # `artifact_hash:<12>` query — defeating the correlation key (caught on the blog
  # validation 2026-06-21).
  defp short_hash(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short_hash(_), do: nil

  defp hash_from_release_node do
    case System.get_env("RELEASE_NODE") do
      node when is_binary(node) ->
        case Regex.run(~r/_([0-9a-f]{12})@/, node) do
          [_, hash] -> hash
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp service do
    config = Application.get_env(:ops_center_runtime, __MODULE__, [])

    Keyword.get(config, :service) ||
      case Application.get_env(:ops_center_runtime, :otp_app) do
        nil -> System.get_env("RELEASE_NAME") || "beam_app"
        app -> to_string(app)
      end
  end

  defp module({mod, _fun, _arity}), do: inspect(mod)
  defp module(_), do: nil

  defp extract_message({:string, msg}), do: IO.chardata_to_string(msg)
  defp extract_message({:report, msg}) when is_map(msg) or is_list(msg), do: inspect(msg)

  defp extract_message({format, args}) when is_list(args) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> inspect({format, args})
  end

  defp extract_message(msg), do: inspect(msg)

  defp timestamp_iso8601(ts) when is_integer(ts) do
    ts |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()
  end

  defp timestamp_iso8601(_), do: DateTime.to_iso8601(DateTime.utc_now())

  defp level_enabled?(level) do
    config = Application.get_env(:ops_center_runtime, __MODULE__, [])
    min_level = Keyword.get(config, :level, :info)
    idx = Enum.find_index(@levels, &(&1 == level)) || 999
    min_idx = Enum.find_index(@levels, &(&1 == min_level)) || 999
    idx <= min_idx
  end

  defp nilify(""), do: nil
  defp nilify(v), do: v

  defp drop_nils(map), do: :maps.filter(fn _k, v -> not is_nil(v) end, map)
end
