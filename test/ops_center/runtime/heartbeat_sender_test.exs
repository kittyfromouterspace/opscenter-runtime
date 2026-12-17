defmodule OpsCenter.Runtime.HeartbeatSenderTest do
  @moduledoc """
  Pins the non-blocking cadence guarantee (2026-06-08 build_agent flap): a slow
  `send_heartbeat/0` (hung `df`, slow migration query, or stalled POST) must
  never delay the next tick, or the heartbeat goes stale and the reconciler
  swaps the running VM. The tick reschedules first and runs the send as a
  single-in-flight monitored task.

  These call the `handle_info/2` callbacks directly — no GenServer or network.
  In the test env the heartbeat env vars are blank, so `send_heartbeat/0` is a
  fast no-op.
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.HeartbeatSender

  test ":tick reschedules the next tick and starts a single in-flight send" do
    assert {:noreply, %{interval: 40, sending: {ref, _started}}} =
             HeartbeatSender.handle_info(:tick, %{interval: 40, sending: nil})

    assert is_reference(ref)
    # Cadence is rescheduled regardless of the send's fate.
    assert_receive :tick, 200
  end

  test ":tick skips a second send while one is recently in-flight" do
    state = %{interval: 10_000, sending: {make_ref(), System.monotonic_time(:millisecond)}}
    assert {:noreply, ^state} = HeartbeatSender.handle_info(:tick, state)
  end

  test ":tick supersedes a send wedged longer than 3 intervals" do
    old = System.monotonic_time(:millisecond) - 60_000
    old_ref = make_ref()

    assert {:noreply, %{sending: {new_ref, _}}} =
             HeartbeatSender.handle_info(:tick, %{interval: 10_000, sending: {old_ref, old}})

    refute new_ref == old_ref
  end

  test ":DOWN for the in-flight send clears the slot; unrelated :DOWN is ignored" do
    ref = make_ref()
    state = %{interval: 10_000, sending: {ref, System.monotonic_time(:millisecond)}}

    assert {:noreply, %{sending: nil}} =
             HeartbeatSender.handle_info({:DOWN, ref, :process, self(), :normal}, state)

    assert {:noreply, ^state} =
             HeartbeatSender.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)
  end

  describe "B-386 self-drain transition (handle_cast :heartbeat_response)" do
    setup do
      prev = Application.get_env(:ops_center_runtime, :drain)

      on_exit(fn ->
        if is_nil(prev),
          do: Application.delete_env(:ops_center_runtime, :drain),
          else: Application.put_env(:ops_center_runtime, :drain, prev)
      end)

      :ok
    end

    test "enters drain + fires on_drain when desired differs from our hash" do
      test_pid = self()
      Application.put_env(:ops_center_runtime, :drain, on_drain: fn -> send(test_pid, :drained) end)

      state = %{interval: 10_000, sending: nil, draining: false, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: true}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "bbbbbbbbbbbb"}, state)

      assert_received :drained
    end

    test "resumes + fires on_resume when desired flips back to our hash mid-drain" do
      test_pid = self()
      Application.put_env(:ops_center_runtime, :drain, on_resume: fn -> send(test_pid, :resumed) end)

      state = %{interval: 10_000, sending: nil, draining: true, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: false}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "aaaaaaaaaaaa"}, state)

      assert_received :resumed
    end

    test "no transition (and no callback) when desired already matches our hash" do
      test_pid = self()
      Application.put_env(:ops_center_runtime, :drain, on_drain: fn -> send(test_pid, :drained) end)

      state = %{interval: 10_000, sending: nil, draining: false, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: false}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "aaaaaaaaaaaa"}, state)

      refute_received :drained
    end

    test "B-639 host-vacate: enters drain when host_drain=true even though the version matches" do
      test_pid = self()
      Application.put_env(:ops_center_runtime, :drain, on_drain: fn -> send(test_pid, :drained) end)

      state = %{interval: 10_000, sending: nil, draining: false, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: true}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "aaaaaaaaaaaa", true}, state)

      assert_received :drained
    end

    test "B-639 host-vacate: resumes when host_drain clears and the version still matches" do
      test_pid = self()
      Application.put_env(:ops_center_runtime, :drain, on_resume: fn -> send(test_pid, :resumed) end)

      state = %{interval: 10_000, sending: nil, draining: true, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: false}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "aaaaaaaaaaaa", false}, state)

      assert_received :resumed
    end

    test "B-639: a 2-arg cast (older control plane) still works, no host-drain" do
      state = %{interval: 10_000, sending: nil, draining: false, own_hash: "aaaaaaaaaaaa"}

      assert {:noreply, %{draining: false}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "aaaaaaaaaaaa"}, state)
    end

    test "fail-safe: a nil own_hash never drains" do
      state = %{interval: 10_000, sending: nil, draining: false, own_hash: nil}

      assert {:noreply, %{draining: false}} =
               HeartbeatSender.handle_cast({:heartbeat_response, "bbbbbbbbbbbb"}, state)
    end
  end
end
