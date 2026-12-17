defmodule OpsCenter.Runtime.SystemMetricsTest do
  use OpsCenter.Runtime.ConfigCase, async: false

  alias OpsCenter.Runtime.SystemMetrics

  test "parse_meminfo extracts total and available memory without regex-heavy parsing" do
    content = """
    MemTotal:        1024000 kB
    MemFree:          100000 kB
    MemAvailable:     768000 kB
    Buffers:           10000 kB
    """

    assert SystemMetrics.parse_meminfo(content) ==
             {:ok, %{total_kb: 1_024_000, available_kb: 768_000}}
  end

  test "parse_meminfo rejects incomplete samples" do
    assert SystemMetrics.parse_meminfo("MemTotal: 1024000 kB\n") == :error
    assert SystemMetrics.parse_meminfo("MemAvailable: 768000 kB\n") == :error
  end

  test "memory_metrics returns OpsCenter heartbeat fields on Linux procfs" do
    metrics = SystemMetrics.memory_metrics()

    assert is_integer(metrics.mem_used_mb)
    assert is_integer(metrics.mem_total_mb)
    assert metrics.mem_total_mb > 0
    assert metrics.mem_used_mb >= 0
    # B-149: guest MemAvailable reported as the truer memory-pressure signal.
    assert is_integer(metrics.mem_available_mb)
    assert metrics.mem_available_mb >= 0
    assert metrics.mem_available_mb <= metrics.mem_total_mb
  end

  test "collect reports memory only — disk is host-sourced (B-190/B-191)" do
    metrics = SystemMetrics.collect()

    assert Map.has_key?(metrics, :mem_used_mb)
    assert Map.has_key?(metrics, :mem_total_mb)
    assert Map.has_key?(metrics, :mem_available_mb)
    # B-190: the in-VM heartbeat no longer ships disk_* — Fusebox.HeartbeatPump
    # is the single writer from the instance zvol. B-191 then removed the disk
    # path + the statvfs NIF from this library entirely (the library is now Rust-free).
    refute Map.has_key?(metrics, :disk_used_mb)
    refute Map.has_key?(metrics, :disk_total_mb)
  end
end
