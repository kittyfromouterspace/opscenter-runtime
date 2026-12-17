defmodule OpsCenter.Runtime.Telemetry do
  @moduledoc """
  Telemetry events emitted by OpsCenter.Runtime.

  All events are prefixed with `[:ops_center_runtime, ...]`.

  ## Upgrade Events

  * `[:ops_center_runtime, :upgrade, :start]` — Emitted when an upgrade begins.
    * Measurements: `%{system_time: integer()}`
    * Metadata: `%{tarball_path: String.t()}`

  * `[:ops_center_runtime, :upgrade, :stop]` — Emitted when an upgrade completes successfully.
    * Measurements: `%{duration: native_time, modules_reloaded: integer(),
        processes_suspended: integer(), processes_upgraded: integer(),
        processes_failed: integer(), static_assets_copied: integer()}`
    * Metadata: `%{tarball_path: String.t()}`

  * `[:ops_center_runtime, :upgrade, :exception]` — Emitted when an upgrade fails.
    * Measurements: `%{duration: native_time}`
    * Metadata: `%{tarball_path: String.t(), kind: :error, reason: term()}`

  ## Process Events

  * `[:ops_center_runtime, :suspend, :stop]` — Emitted after suspending processes.
    * Measurements: `%{duration: native_time, count: integer()}`

  * `[:ops_center_runtime, :reload, :stop]` — Emitted after reloading modules.
    * Measurements: `%{duration: native_time, count: integer()}`

  * `[:ops_center_runtime, :resume, :stop]` — Emitted after resuming processes.
    * Measurements: `%{duration: native_time, count: integer()}`

  ## Health Check Events

  * `[:ops_center_runtime, :health_check, :stop]` — Emitted when a health check is served.
    * Measurements: `%{duration: native_time}`
    * Metadata: `%{status: :ok | :degraded}`
  """

  @doc """
  Emits a `:telemetry` span for the given event prefix.

  Returns `{result, measurements}` where measurements includes `:duration`.
  """
  def span(event_prefix, metadata, fun) do
    :telemetry.span(event_prefix, metadata, fn ->
      result = fun.()
      {result, %{}}
    end)
  end
end
