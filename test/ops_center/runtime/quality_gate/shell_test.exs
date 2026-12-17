defmodule OpsCenter.Runtime.QualityGate.ShellTest do
  @moduledoc """
  The Shell helper: exit-code mapping, nice wrapping, cd/env handling,
  and the unavailable-command skip.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.QualityGate.Shell

  test "a zero exit maps to :ok with combined output" do
    result = Shell.run("echo", ["hello"])
    assert result.status == :ok
    assert result.output =~ "hello"
    assert result.error == nil
  end

  test "a non-zero exit maps to :error" do
    result = Shell.run("sh", ["-c", "echo boom >&2; exit 3"])
    assert result.status == :error
    assert result.output =~ "boom"
    assert result.error == {:exit, 3}
  end

  test "warn_exit maps that exit code to :warning" do
    result = Shell.run("sh", ["-c", "echo drifted; exit 2"], warn_exit: 2)
    assert result.status == :warning
    assert result.error == nil
    assert result.output =~ "drifted"
  end

  test "cd runs the command in the given directory" do
    tmp = Path.join(System.tmp_dir!(), "qg_shell_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    result = Shell.run("pwd", [], cd: tmp)
    assert result.status == :ok
    assert String.trim(result.output) == tmp

    File.rm_rf!(tmp)
  end

  test "env passes extra environment variables" do
    result = Shell.run("sh", ["-c", "echo $QGH_TEST_VAR"], env: %{"QGH_TEST_VAR" => "opscenter"})
    assert result.output =~ "opscenter"
  end

  test "nice prefixes the command and still runs it" do
    result = Shell.run("echo", ["niced"], nice: 15)
    assert result.status == :ok
    assert result.output =~ "niced"
  end

  test "skip_if_unavailable returns :skip for a missing binary" do
    result = Shell.run("definitely-not-a-real-binary-xyz", [], skip_if_unavailable: true)
    assert result.status == :skip
    assert result.output =~ "not available"
  end

  test "a missing binary without skip_if_unavailable is :error" do
    result = Shell.run("definitely-not-a-real-binary-xyz", [])
    assert result.status == :error
  end

  test "from_exit/2 maps an exit code directly" do
    assert Shell.from_exit({"output", 0}).status == :ok
    assert Shell.from_exit({"output", 1}).status == :error
    assert Shell.from_exit({"output", 2}, warn_exit: 2).status == :warning
  end
end
