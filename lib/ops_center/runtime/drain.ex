defmodule OpsCenter.Runtime.Drain do
  @moduledoc """
  Self-drain policy for hands-off, idle-gated rollout (B-386,
  `ingest-fleet-scaling`).

  When OpsCenter reflects the project's `desired_version` back in the heartbeat
  response (B-387) and it differs from THIS VM's running artifact hash, the node
  knows it is the **outgoing** version. `OpsCenter.Runtime.HeartbeatSender` then enters
  *drain*:

    * it invokes the host app's `on_drain` callback — e.g. pause heavy Oban
      queues so the VM stops *claiming new* long-running work; and
    * it reports `drain_safe` (the app's `idle?` callback) up on every heartbeat,

  so the OpsCenter reconciler can hold `:swap_reap_old` until in-flight work
  finishes (the `:drain_when_idle` rollout strategy, B-387). This replaces the
  manual `version_pinned` "advance the pin between runs" toil with automatic
  convergence that never interrupts an in-flight job.

  Universal: any project embedding `:ops_center_runtime` gets the mechanism. Opt in
  by configuring callbacks; with none configured it is a safe no-op
  (`idle? -> true`, so a stateless app reports `drain_safe` immediately and is
  reaped as soon as the new VM is serving):

      config :ops_center_runtime, :drain,
        on_drain:  fn -> MyApp.pause_heavy_queues() end,
        on_resume: fn -> MyApp.resume_heavy_queues() end,
        idle?:     fn -> MyApp.no_inflight_heavy_jobs?() end

  `on_resume` fires only if `desired_version` flips back to this VM's hash while
  draining (e.g. an operator rolled the intent back) — the swap was abandoned, so
  the app un-pauses. All callbacks are wrapped: a raising callback is logged and
  treated as the safe default (`:ok` / `true`), never crashing the heartbeat.
  """

  require Logger

  @doc """
  This VM's running artifact hash, normalised to the fleet-standard 12-char
  short hash (matches fusebox/serial/ops_center). Prefers `ARTIFACT_HASH`, then
  derives it from `RELEASE_NODE` (`<slug>_<hash>@ip`). `nil` in dev/test or
  before env is written — and a `nil` own-hash never drains (fail-safe).
  """
  @spec own_hash() :: String.t() | nil
  def own_hash do
    case System.get_env("ARTIFACT_HASH") do
      h when is_binary(h) and h != "" -> String.slice(h, 0, 12)
      _ -> hash_from_release_node()
    end
  end

  @doc """
  Should this VM drain? True only when both hashes are known and the desired
  version differs from ours — i.e. we are the outgoing replica. A `nil` on
  either side (dev/test, OpsCenter not reflecting yet) is fail-safe `false`.
  """
  @spec should_drain?(String.t() | nil, String.t() | nil) :: boolean()
  def should_drain?(desired_version, own_hash)

  def should_drain?(desired, own) when is_binary(desired) and is_binary(own), do: String.slice(desired, 0, 12) != own

  def should_drain?(_desired, _own), do: false

  @doc "Invoke the host app's `on_drain` callback (pause heavy work). Safe no-op if unset."
  @spec on_drain() :: :ok
  def on_drain, do: run(:on_drain)

  @doc "Invoke the host app's `on_resume` callback (un-pause). Safe no-op if unset."
  @spec on_resume() :: :ok
  def on_resume, do: run(:on_resume)

  @doc """
  The host app's idle signal — true when no in-flight heavy work remains, so it
  is safe to reap this VM. Defaults to `true` (stateless app) when unconfigured.
  """
  @spec idle?() :: boolean()
  def idle? do
    case fetch(:idle?) do
      fun when is_function(fun, 0) -> !!safe(fun, true)
      _ -> true
    end
  end

  # -- private --------------------------------------------------------

  defp run(key) do
    case fetch(key) do
      fun when is_function(fun, 0) -> safe(fun, :ok)
      _ -> :ok
    end

    :ok
  end

  defp fetch(key), do: :ops_center_runtime |> Application.get_env(:drain, []) |> Keyword.get(key)

  defp safe(fun, default) do
    fun.()
  rescue
    e ->
      Logger.warning("[drain] callback raised: #{Exception.message(e)}")
      default
  catch
    kind, reason ->
      Logger.warning("[drain] callback threw: #{inspect({kind, reason})}")
      default
  end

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
end
