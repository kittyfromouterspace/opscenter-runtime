defmodule OpsCenter.Runtime.SecretsTest do
  use OpsCenter.Runtime.ConfigCase, async: false

  setup do
    token_path = Path.join(System.tmp_dir!(), "ops-center-runtime-token-#{System.unique_integer([:positive])}")
    endpoint_path = Path.join(System.tmp_dir!(), "ops-center-runtime-endpoint-#{System.unique_integer([:positive])}")

    Application.put_env(:ops_center_runtime, OpsCenter.Runtime.Secrets,
      token_path: token_path,
      endpoint_path: endpoint_path
    )

    on_exit(fn ->
      File.rm(token_path)
      File.rm(endpoint_path)
      System.delete_env("OPS_CENTER_URL")
    end)

    %{token_path: token_path, endpoint_path: endpoint_path}
  end

  test "bootstrap is a no-op when no boot token is present" do
    assert OpsCenter.Runtime.Secrets.bootstrap!() == :noop
    assert OpsCenter.Runtime.Secrets.bundle() == nil
    assert OpsCenter.Runtime.Secrets.fetch("DATABASE_URL") == :error
  end

  test "fetch! raises a useful message before bootstrap has loaded a bundle" do
    assert_raise RuntimeError, ~r/bundle not loaded/, fn ->
      OpsCenter.Runtime.Secrets.fetch!("DATABASE_URL")
    end
  end

  test "refresh reports no endpoint when neither env nor endpoint file is present" do
    assert OpsCenter.Runtime.Secrets.refresh!() == {:error, :no_endpoint}
  end

  test "a test run never bootstraps, even with a boot token and an endpoint (B-2290)", %{
    token_path: token_path,
    endpoint_path: endpoint_path
  } do
    File.write!(token_path, "boot-token")
    # An endpoint that would hang the retry ladder if it were ever contacted.
    File.write!(endpoint_path, "http://192.0.2.1:4000")

    assert OpsCenter.Runtime.Secrets.bootstrap!() == :noop
    assert OpsCenter.Runtime.Secrets.bundle() == nil
  end

  test "bootstrap_allowed?: releases and :prod yes, other Mix envs no, config overrides" do
    alias OpsCenter.Runtime.Secrets

    assert Secrets.bootstrap_allowed?(nil)
    assert Secrets.bootstrap_allowed?(:prod)
    refute Secrets.bootstrap_allowed?(:test)
    refute Secrets.bootstrap_allowed?(:dev)

    Application.put_env(
      :ops_center_runtime,
      Secrets,
      Keyword.put(Application.get_env(:ops_center_runtime, Secrets, []), :bootstrap, true)
    )

    assert Secrets.bootstrap_allowed?(:test)

    Application.put_env(
      :ops_center_runtime,
      Secrets,
      Keyword.put(Application.get_env(:ops_center_runtime, Secrets, []), :bootstrap, false)
    )

    refute Secrets.bootstrap_allowed?(:prod)
  end

  test "mix_env: a release that ships Mix without running it reads as a release" do
    # Under `mix test` Mix is running.
    assert OpsCenter.Runtime.Secrets.mix_env() == :test
    # Mix loaded but not started (no Mix.State table) must not call Mix.env/0,
    # which raises badarg there.
    assert OpsCenter.Runtime.Secrets.mix_env(false) == nil
  end

  test "bootstrap no-ops when token is present but endpoint is absent", %{token_path: token_path} do
    File.write!(token_path, "boot-token")

    assert OpsCenter.Runtime.Secrets.bootstrap!() == :noop
    assert OpsCenter.Runtime.Secrets.bundle() == nil
  end

  describe "offline-boot fallback (B-2849)" do
    setup %{token_path: token_path, endpoint_path: endpoint_path} do
      fallback_path =
        Path.join(System.tmp_dir!(), "ops-center-runtime-fallback-#{System.unique_integer([:positive])}")

      Application.put_env(:ops_center_runtime, OpsCenter.Runtime.Secrets,
        token_path: token_path,
        endpoint_path: endpoint_path,
        fallback_path: fallback_path
      )

      on_exit(fn ->
        File.rm(fallback_path)
        System.delete_env("DB_PASSWORD")
        System.delete_env("SECRET_KEY_BASE")
      end)

      %{fallback_path: fallback_path}
    end

    test "fallback_bundle: missing file → :error", %{fallback_path: fallback_path} do
      assert OpsCenter.Runtime.Secrets.fallback_bundle() == :error
      refute File.exists?(fallback_path)
    end

    test "fallback_bundle: malformed JSON → :error", %{fallback_path: fallback_path} do
      File.write!(fallback_path, "{not json")

      assert OpsCenter.Runtime.Secrets.fallback_bundle() == :error
    end

    test "fallback_bundle: wrong shape or empty bundle → :error", %{fallback_path: fallback_path} do
      File.write!(fallback_path, Jason.encode!(%{"other" => %{}}))
      assert OpsCenter.Runtime.Secrets.fallback_bundle() == :error

      File.write!(fallback_path, Jason.encode!(%{"bundle" => %{}}))
      assert OpsCenter.Runtime.Secrets.fallback_bundle() == :error
    end

    test "bootstrap_from_fallback!: applies to cache + env, then DELETES the file (one-shot)", %{
      fallback_path: fallback_path
    } do
      File.write!(
        fallback_path,
        Jason.encode!(%{"bundle" => %{"DB_PASSWORD" => "hunter2", "SECRET_KEY_BASE" => "abc"}})
      )

      assert OpsCenter.Runtime.Secrets.bootstrap_from_fallback!() == :ok

      # One-shot: consumed means gone.
      refute File.exists?(fallback_path)

      # Applied to both surfaces the rest of runtime.exs reads.
      assert OpsCenter.Runtime.Secrets.bundle() == %{"DB_PASSWORD" => "hunter2", "SECRET_KEY_BASE" => "abc"}
      assert System.get_env("DB_PASSWORD") == "hunter2"
    end
  end
end
