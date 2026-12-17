defmodule OpsCenter.Runtime.SystemMetrics do
  @moduledoc """
  Low-overhead in-VM **memory** metrics for Firecracker guests.

  This intentionally avoids `:os_mon`. Its `cpu_sup` / `memsup` helpers use
  external port programs that can die under heavy load and trigger supervisor
  restart escalation.

  ## Memory — the guest is the source of truth

  Guest memory comes directly from `/proc/meminfo` and remains an in-VM fact:
  B-117 proved the host cannot see Firecracker guest memory pressure (the
  guest's page cache is charged as host `anon`), so `mem_*` / `mem_available_mb`
  stay here.

  ## Disk — host-sourced, not reported here

  Disk is **not** memory. On ZFS a VM's rootfs is an instance zvol whose
  `logicalreferenced`/`volsize` is host-observable, so `Fusebox.HeartbeatPump`
  is the single writer of `disk_used_mb`/`disk_total_mb` (B-190, manifest §3.3).
  This module reports **memory only**. It compiles no native code, so every
  project that embeds this library builds without a Rust toolchain step.

  The heartbeat omits a metric when collection fails, preserving the previous
  good value in OpsCenter instead of reporting bogus zeroes.
  """

  @doc """
  Returns the guest memory metrics for the in-VM heartbeat (B-190: memory only;
  disk is host-sourced by `Fusebox.HeartbeatPump` from the instance zvol).
  """
  @spec collect() :: map()
  def collect do
    memory_metrics()
  end

  @doc false
  def memory_metrics do
    with {:ok, content} <- File.read("/proc/meminfo"),
         {:ok, %{total_kb: total_kb, available_kb: available_kb}} <- parse_meminfo(content) do
      %{
        mem_used_mb: div(total_kb - available_kb, 1024),
        mem_total_mb: div(total_kb, 1024),
        # B-149: report the guest's true `MemAvailable` — what the guest could
        # allocate without reclaim thrashing — as the accurate VM memory signal.
        # `mem_used` (total - available) is a derived figure; this is the kernel's
        # own estimate. Additive/backward-compatible: OpsCenter's `maybe_put_int`
        # ignores the key on older control planes that don't yet store it.
        mem_available_mb: div(available_kb, 1024)
      }
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  @doc false
  def parse_meminfo(content) when is_binary(content) do
    values =
      content
      |> String.split("\n", trim: true)
      |> Enum.reduce(%{}, fn
        "MemTotal:" <> rest, acc -> put_kb(acc, :total_kb, rest)
        "MemAvailable:" <> rest, acc -> put_kb(acc, :available_kb, rest)
        _line, acc -> acc
      end)

    case values do
      %{total_kb: total_kb, available_kb: available_kb}
      when is_integer(total_kb) and total_kb > 0 and is_integer(available_kb) and available_kb >= 0 ->
        {:ok, values}

      _ ->
        :error
    end
  end

  defp put_kb(acc, key, rest) do
    case rest |> String.trim_leading() |> Integer.parse() do
      {value, _unit} -> Map.put(acc, key, value)
      :error -> acc
    end
  end
end
