defmodule OpsCenter.Runtime.DrainTest do
  @moduledoc """
  Pins the B-386 self-drain policy: own-hash resolution, the outgoing-version
  decision, and the host-app callback contract (opt-in, safe no-op default,
  raise-tolerant).
  """
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.Drain

  setup do
    prev_drain = Application.get_env(:ops_center_runtime, :drain)
    prev_ah = System.get_env("ARTIFACT_HASH")
    prev_rn = System.get_env("RELEASE_NODE")

    on_exit(fn ->
      restore_env("ARTIFACT_HASH", prev_ah)
      restore_env("RELEASE_NODE", prev_rn)

      if is_nil(prev_drain),
        do: Application.delete_env(:ops_center_runtime, :drain),
        else: Application.put_env(:ops_center_runtime, :drain, prev_drain)
    end)

    :ok
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, val), do: System.put_env(key, val)

  describe "own_hash/0" do
    test "prefers ARTIFACT_HASH, normalised to 12 chars" do
      System.put_env("ARTIFACT_HASH", "0123456789abcdef0123456789abcdef")
      assert Drain.own_hash() == "0123456789ab"
    end

    test "derives from RELEASE_NODE (<slug>_<hash>@ip) when ARTIFACT_HASH is unset" do
      System.delete_env("ARTIFACT_HASH")
      System.put_env("RELEASE_NODE", "my_app_build_72459beb2904@10.0.6.59")
      assert Drain.own_hash() == "72459beb2904"
    end

    test "nil when neither is resolvable (fail-safe: a nil own-hash never drains)" do
      System.delete_env("ARTIFACT_HASH")
      System.put_env("RELEASE_NODE", "no-hash-here@host")
      assert Drain.own_hash() == nil
    end
  end

  describe "should_drain?/2" do
    test "true only when both known and the desired version differs from ours" do
      assert Drain.should_drain?("bbbbbbbbbbbb", "aaaaaaaaaaaa")
      # desired is normalised to 12 chars before comparing
      assert Drain.should_drain?("bbbbbbbbbbbb0000", "aaaaaaaaaaaa")
    end

    test "false when they match (same version — not outgoing)" do
      refute Drain.should_drain?("aaaaaaaaaaaa", "aaaaaaaaaaaa")
      refute Drain.should_drain?("aaaaaaaaaaaa9999", "aaaaaaaaaaaa")
    end

    test "false (fail-safe) when either side is nil/unknown" do
      refute Drain.should_drain?(nil, "aaaaaaaaaaaa")
      refute Drain.should_drain?("bbbbbbbbbbbb", nil)
      refute Drain.should_drain?(nil, nil)
    end
  end

  describe "callbacks" do
    test "on_drain/on_resume fire the configured host callbacks" do
      test_pid = self()

      Application.put_env(:ops_center_runtime, :drain,
        on_drain: fn -> send(test_pid, :drained) end,
        on_resume: fn -> send(test_pid, :resumed) end
      )

      assert Drain.on_drain() == :ok
      assert_received :drained
      assert Drain.on_resume() == :ok
      assert_received :resumed
    end

    test "on_drain is a safe :ok no-op when unconfigured" do
      Application.delete_env(:ops_center_runtime, :drain)
      assert Drain.on_drain() == :ok
      assert Drain.on_resume() == :ok
    end

    test "idle? defaults to true (stateless app reports drain_safe immediately)" do
      Application.delete_env(:ops_center_runtime, :drain)
      assert Drain.idle?() == true
    end

    test "idle? reflects the configured callback" do
      Application.put_env(:ops_center_runtime, :drain, idle?: fn -> false end)
      refute Drain.idle?()

      Application.put_env(:ops_center_runtime, :drain, idle?: fn -> true end)
      assert Drain.idle?()
    end

    # NOTE (B-1474/B-1467): the `assert Drain.idle?() == true` below pins the
    # PRE-fix contract — a configured-but-failing idle check is indistinguishable
    # from a stateless app. When B-1467 lands, that assertion must flip to
    # `:unknown` together with the probe tagged `review_probe: "SDK-02"` below.
    test "a raising callback is caught and treated as the safe default" do
      Application.put_env(:ops_center_runtime, :drain,
        on_drain: fn -> raise "boom" end,
        idle?: fn -> raise "boom" end
      )

      assert Drain.on_drain() == :ok
      # idle? falls back to true (safe: don't block reaping on a broken callback)
      assert Drain.idle?() == true
    end

    @tag :review_probe
    @tag review_probe: "SDK-02"
    test "SDK-02 (B-1467): a configured idle check that raises is :unknown, never drain_safe" do
      Application.put_env(:ops_center_runtime, :drain, idle?: fn -> raise "boom" end)

      # DESIRED (B-1467): a CONFIGURED app whose idle check fails reports
      # :unknown — losing the ability to see in-flight work must never read as
      # "there is none", or a DB outage during a long job authorizes a
      # destructive reap. (The unconfigured stateless default stays `true`.)
      # TODAY: `!!safe(fun, true)` maps the raise to `true` — drain_safe.
      assert Drain.idle?() == :unknown,
             "a raising idle check reported #{inspect(Drain.idle?())}; expected :unknown"
    end
  end
end
