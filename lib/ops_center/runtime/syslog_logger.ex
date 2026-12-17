defmodule OpsCenter.Runtime.SyslogLogger do
  @moduledoc """
  Erlang `:logger_handler` that ships application logs to the host's rsyslog
  via UDP. The host's rsyslog forwards everything to VictoriaLogs.

  Automatically installed by `OpsCenter.Runtime.Application` on startup. Uses the
  Elixir release name (`RELEASE_NAME`) as the syslog app name so logs are
  properly attributed to the correct project in VictoriaLogs.

  Sends RFC 3164 BSD syslog messages to the VM's gateway IP (the host bridge)
  on port 514. Fire-and-forget UDP — never blocks the caller.

  ## Configuration

      config :ops_center_runtime, OpsCenter.Runtime.SyslogLogger,
        host: "10.0.0.1",          # optional; default is the VM's route gateway
        port: 514,                  # default: standard syslog
        facility: :local0,          # default: local0
        app_name: "my_app",         # default: RELEASE_NAME env var
        level: :info                # default: info (minimum level to ship)

  All config is optional — sensible defaults are derived from the environment.
  """

  @behaviour :logger_handler

  @facilities %{
    kern: 0,
    user: 1,
    mail: 2,
    daemon: 3,
    auth: 4,
    syslog: 5,
    lpr: 6,
    news: 7,
    uucp: 8,
    cron: 9,
    authpriv: 10,
    ftp: 11,
    local0: 16,
    local1: 17,
    local2: 18,
    local3: 19,
    local4: 20,
    local5: 21,
    local6: 22,
    local7: 23
  }

  @severities %{
    emergency: 0,
    alert: 1,
    critical: 2,
    error: 3,
    warning: 4,
    notice: 5,
    info: 6,
    debug: 7
  }

  @levels [:emergency, :alert, :critical, :error, :warning, :notice, :info, :debug]

  @impl :logger_handler
  def adding_handler(config), do: {:ok, config}

  @impl :logger_handler
  def removing_handler(_config), do: :ok

  @impl :logger_handler
  def changing_config(_set_or_update, _old_config, new_config), do: {:ok, new_config}

  @impl :logger_handler
  def log(%{level: level} = event, _config) do
    config = Application.get_env(:ops_center_runtime, __MODULE__, [])
    min_level = Keyword.get(config, :level, :info)

    if level_enabled?(level, min_level) do
      host = Keyword.get(config, :host, default_host())
      port = Keyword.get(config, :port, 514)
      facility = Keyword.get(config, :facility, :local0)
      app_name = Keyword.get(config, :app_name, default_app_name())

      message = format_syslog(event, facility, app_name)

      case :gen_udp.open(0, [:binary]) do
        {:ok, socket} ->
          :gen_udp.send(socket, ~c"#{host}", port, message)
          :gen_udp.close(socket)

        _ ->
          :ok
      end
    end

    :ok
  end

  defp format_syslog(event, facility, app_name) do
    severity = Map.get(@severities, event.level, 6)
    facility_code = Map.get(@facilities, facility, 16)
    priority = facility_code * 8 + severity

    timestamp = format_timestamp(event.meta[:time])
    msg = extract_message(event.msg)
    metadata = format_metadata(event.meta, app_name)

    # RFC 3164: <PRI>TIMESTAMP HOSTNAME APP-NAME[PID]: MSG
    # Structured metadata is appended as key=value pairs for VictoriaLogs indexing
    "<#{priority}>#{timestamp} #{hostname()} #{app_name}[#{:os.getpid()}]: #{metadata}#{msg}"
  end

  defp format_metadata(meta, app_name) do
    otp_app = Application.get_env(:ops_center_runtime, :otp_app)

    version =
      if otp_app do
        case Application.spec(otp_app, :vsn) do
          nil -> nil
          vsn -> to_string(vsn)
        end
      end

    pairs =
      [
        {"app", app_name},
        {"node", to_string(node())},
        {"version", version},
        {"request_id", meta[:request_id]},
        {"module", format_module(meta[:mfa])},
        {"server", System.get_env("RELEASE_NODE")}
      ]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)

    case pairs do
      [] -> ""
      _ -> Enum.join(pairs, " ") <> " "
    end
  end

  defp format_module({mod, _fun, _arity}), do: inspect(mod)
  defp format_module(_), do: nil

  defp extract_message({:string, msg}), do: IO.chardata_to_string(msg)
  defp extract_message({:report, msg}) when is_map(msg), do: inspect(msg)
  defp extract_message({:report, msg}) when is_list(msg), do: inspect(msg)

  defp extract_message({format, args}) when is_list(args) do
    format |> :io_lib.format(args) |> IO.chardata_to_string()
  rescue
    _ -> inspect({format, args})
  end

  defp extract_message(msg), do: inspect(msg)

  defp format_timestamp(nil), do: format_bsd_timestamp(DateTime.utc_now())

  defp format_timestamp(timestamp) when is_integer(timestamp) do
    timestamp |> DateTime.from_unix!(:microsecond) |> format_bsd_timestamp()
  end

  defp format_timestamp(_), do: format_bsd_timestamp(DateTime.utc_now())

  # BSD syslog timestamp: "Apr 10 09:15:33"
  defp format_bsd_timestamp(dt) do
    months = ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)
    month = Enum.at(months, dt.month - 1)
    day = dt.day |> Integer.to_string() |> String.pad_leading(2)
    time = Calendar.strftime(dt, "%H:%M:%S")
    "#{month} #{day} #{time}"
  end

  defp hostname do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  defp level_enabled?(level, min_level) do
    level_idx = Enum.find_index(@levels, &(&1 == level)) || 999
    min_idx = Enum.find_index(@levels, &(&1 == min_level)) || 999
    level_idx <= min_idx
  end

  # Default host: the VM's default route gateway, where the host bridge rsyslog
  # listener normally sits. This avoids baking server names or bridge subnets
  # into the shared library.
  defp default_host do
    System.get_env("SYSLOG_HOST") ||
      default_route_gateway() ||
      "127.0.0.1"
  end

  defp default_route_gateway do
    with {:ok, content} <- File.read("/proc/net/route") do
      route_gateway(content)
    end
  rescue
    _ -> nil
  end

  @doc false
  def route_gateway(content) when is_binary(content) do
    with line when is_binary(line) <-
           content
           |> String.split("\n", trim: true)
           |> Enum.find(&default_route_line?/1),
         [_iface, _destination, gateway_hex | _rest] <- String.split(line, ~r/\s+/, trim: true),
         {:ok, octets} <- decode_route_gateway(gateway_hex) do
      Enum.join(octets, ".")
    else
      _ -> nil
    end
  end

  defp default_route_line?(line) do
    case String.split(line, ~r/\s+/, trim: true) do
      [_iface, "00000000", gateway | _rest] -> gateway != "00000000"
      _ -> false
    end
  end

  defp decode_route_gateway(hex) when byte_size(hex) == 8 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<a, b, c, d>>} -> {:ok, [d, c, b, a]}
      :error -> :error
    end
  end

  # Default app name: derive from otp_app config (= project slug).
  # Falls back to RELEASE_NAME for projects that haven't set otp_app.
  defp default_app_name do
    case Application.get_env(:ops_center_runtime, :otp_app) do
      nil -> System.get_env("RELEASE_NAME") || "beam_app"
      app -> to_string(app)
    end
  end
end
