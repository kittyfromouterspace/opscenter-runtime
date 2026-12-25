defmodule OpsCenter.Runtime.VictoriaLogsLoggerTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.VictoriaLogsLogger
  alias OpsCenter.Runtime.VictoriaLogsLogger.Shipper

  defp event(level, msg, meta \\ %{}) do
    %{level: level, msg: {:string, msg}, meta: meta}
  end

  describe "build_entry/1" do
    test "carries the core queryable fields with source=app" do
      entry = VictoriaLogsLogger.build_entry(event(:info, "hello"))

      assert entry["_msg"] == "hello"
      assert entry["level"] == "info"
      assert entry["source"] == "app"
      assert entry["component"] == "app"
      assert is_binary(entry["_time"])
      assert is_binary(entry["service"])
    end

    test "per-line Logger metadata overrides artifact_hash + component (ops_center reconciler path)" do
      entry =
        VictoriaLogsLogger.build_entry(
          event(:warning, "deploying", %{artifact_hash: "abc123def456", component: :reconciler})
        )

      assert entry["artifact_hash"] == "abc123def456"
      assert entry["component"] == "reconciler"
      assert entry["level"] == "warning"
    end

    test "normalizes to the 12-char short hash (full ARTIFACT_HASH env, then RELEASE_NODE)" do
      # Full 64-ish hash from env must be truncated to 12 so it matches the
      # fusebox/serial/migrate side's 12-char key (blog validation 2026-06-21).
      System.put_env("ARTIFACT_HASH", "ddff005a03783632c97680d879bfe2b5ea99c6be")
      on_exit(fn -> System.delete_env("ARTIFACT_HASH") end)
      assert VictoriaLogsLogger.build_entry(event(:info, "x"))["artifact_hash"] == "ddff005a0378"

      System.delete_env("ARTIFACT_HASH")
      System.put_env("RELEASE_NODE", "my_app_0123456789ab@10.10.1.5")
      on_exit(fn -> System.delete_env("RELEASE_NODE") end)
      assert VictoriaLogsLogger.build_entry(event(:info, "x"))["artifact_hash"] == "0123456789ab"
    end

    test "drops nil fields (no empty request_id/module/artifact_hash)" do
      System.delete_env("ARTIFACT_HASH")
      System.delete_env("RELEASE_NODE")
      entry = VictoriaLogsLogger.build_entry(event(:info, "x"))

      refute Map.has_key?(entry, "request_id")
      refute Map.has_key?(entry, "module")
      refute Map.has_key?(entry, "artifact_hash")
    end
  end

  describe "build_entry/1 environment fields (B-64)" do
    setup do
      on_exit(fn ->
        System.delete_env("OPS_CENTER_ENVIRONMENT")
        System.delete_env("OPS_CENTER_ENV_PAIR")
      end)
    end

    test "carries environment and env_pair when core sets them" do
      System.put_env("OPS_CENTER_ENVIRONMENT", "test")
      System.put_env("OPS_CENTER_ENV_PAIR", "example_app")

      entry = VictoriaLogsLogger.build_entry(event(:error, "boom"))

      assert entry["environment"] == "test"
      assert entry["env_pair"] == "example_app"
    end

    test "a live project without a pair carries only environment" do
      System.put_env("OPS_CENTER_ENVIRONMENT", "live")
      System.delete_env("OPS_CENTER_ENV_PAIR")

      entry = VictoriaLogsLogger.build_entry(event(:info, "x"))

      assert entry["environment"] == "live"
      refute Map.has_key?(entry, "env_pair")
    end

    test "unset or empty variables leave both keys out" do
      System.delete_env("OPS_CENTER_ENVIRONMENT")
      System.put_env("OPS_CENTER_ENV_PAIR", "")

      entry = VictoriaLogsLogger.build_entry(event(:info, "x"))

      refute Map.has_key?(entry, "environment")
      refute Map.has_key?(entry, "env_pair")
    end
  end

  describe "Shipper idle liveness line (2026-10-08)" do
    test "due only after idle_beat_ms with nothing shipped, and never without a target" do
      state = %{url: "http://h:9428/insert/jsonline", last_shipped: 0}

      refute Shipper.idle_beat?(state, 299_999)
      assert Shipper.idle_beat?(state, 300_000)
      refute Shipper.idle_beat?(%{state | url: nil}, 10_000_000)
    end

    test "can be switched off" do
      Application.put_env(:ops_center_runtime, VictoriaLogsLogger, idle_beat_ms: :off)
      on_exit(fn -> Application.delete_env(:ops_center_runtime, VictoriaLogsLogger) end)

      refute Shipper.idle_beat?(%{url: "http://h", last_shipped: 0}, 10_000_000)
    end

    test "the beat is a normal entry, tagged as the shipper's own" do
      entry = Shipper.liveness_entry()

      assert entry["_msg"] =~ "[log-shipper] idle"
      assert entry["component"] == "log_shipper"
      assert entry["level"] == "info"
      assert is_binary(entry["service"])
    end
  end

  describe "Shipper.ingest_url/0" do
    test "builds the jsonline ingest URL from a configured host" do
      prev = Application.get_env(:ops_center_runtime, VictoriaLogsLogger)
      Application.put_env(:ops_center_runtime, VictoriaLogsLogger, host: "10.0.5.1")
      on_exit(fn -> restore(VictoriaLogsLogger, prev) end)

      assert Shipper.ingest_url() == "http://10.0.5.1:9428/insert/jsonline"
    end

    test "honours a custom port" do
      prev = Application.get_env(:ops_center_runtime, VictoriaLogsLogger)
      Application.put_env(:ops_center_runtime, VictoriaLogsLogger, host: "10.0.0.1", port: 9999)
      on_exit(fn -> restore(VictoriaLogsLogger, prev) end)

      assert Shipper.ingest_url() == "http://10.0.0.1:9999/insert/jsonline"
    end
  end

  defp restore(key, nil), do: Application.delete_env(:ops_center_runtime, key)
  defp restore(key, prev), do: Application.put_env(:ops_center_runtime, key, prev)
end
