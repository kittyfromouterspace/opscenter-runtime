defmodule OpsCenter.Runtime.QualityGate.Steps.FleetConformanceTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.QualityGate.Steps.FleetConformance

  @agents """
  # AGENTS.md
  Run `scripts/quality.sh gate` before every push.
  Shared: deps/ops_center_runtime/docs/quality-gate.md, deps/ops_center_runtime/docs/agent-workflow.md
  """

  @manifest %{
    "schema" => 1,
    "name" => "fixture",
    "gate" => %{"command" => "scripts/quality.sh gate", "fix_command" => "scripts/quality.sh fix"},
    "docs" => %{"agents" => "AGENTS.md"},
    "conventions" => ["shared_docs", "no_git_hooks", "no_file_backlog"]
  }

  setup do
    cwd = Path.join(System.tmp_dir!(), "fleet_conformance_#{System.unique_integer([:positive])}")
    File.mkdir_p!(cwd)
    {_, 0} = System.cmd("git", ["init", "-q"], cd: cwd)
    on_exit(fn -> File.rm_rf!(cwd) end)
    {:ok, %{cwd: cwd}}
  end

  # A conformant fixture repo; each test then breaks one thing.
  defp conformant!(cwd, manifest \\ @manifest) do
    write!(cwd, ".opscenter/repo.json", Jason.encode!(manifest))
    write!(cwd, "AGENTS.md", @agents)
  end

  defp write!(cwd, rel, body) do
    path = Path.join(cwd, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, body)
  end

  defp track!(cwd, rel) do
    write!(cwd, rel, "x")
    {_, 0} = System.cmd("git", ["add", "-f", rel], cd: cwd)
  end

  test "a conformant repo passes", %{cwd: cwd} do
    # Arrange
    conformant!(cwd)

    # Act
    result = FleetConformance.run(cwd: cwd)

    # Assert
    assert result.status == :ok
  end

  test "a missing manifest skips: conformance is opt-in", %{cwd: cwd} do
    write!(cwd, "AGENTS.md", @agents)

    assert %{status: :skip, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ "no .opscenter/repo.json"
  end

  test "opinionated conventions apply only when the manifest lists them", %{cwd: cwd} do
    # Arrange: a manifest without "conventions", plus everything those rules flag
    conformant!(cwd, Map.delete(@manifest, "conventions"))
    write!(cwd, "AGENTS.md", "# AGENTS.md\nRun `scripts/quality.sh gate`.\n")
    write!(cwd, ".githooks/pre-commit", "#!/bin/sh")
    track!(cwd, "BACKLOG.md")

    # Act + Assert
    assert %{status: :ok} = FleetConformance.run(cwd: cwd)
  end

  test "an unknown convention name fails (typo guard)", %{cwd: cwd} do
    conformant!(cwd, Map.put(@manifest, "conventions", ["no_git_hook"]))

    assert %{status: :error, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ ~s(unknown convention "no_git_hook")
  end

  test "invalid JSON and missing required keys fail", %{cwd: cwd} do
    write!(cwd, ".opscenter/repo.json", "{nope")
    assert cwd |> FleetConformance.findings() |> hd() |> elem(1) =~ "not valid JSON"

    conformant!(cwd, Map.delete(@manifest, "gate"))
    msgs = cwd |> FleetConformance.findings() |> Enum.map(&elem(&1, 1))
    assert Enum.any?(msgs, &(&1 =~ "missing required string gate.command"))
  end

  test "a docs path that does not exist fails", %{cwd: cwd} do
    conformant!(cwd, put_in(@manifest, ["docs", "onboarding"], "wiki/nope.md"))

    assert {:error, msg} = Enum.find(FleetConformance.findings(cwd), &match?({:error, _}, &1))
    assert msg =~ "docs.onboarding points at wiki/nope.md"
  end

  test "AGENTS.md without the gate command or the shared docs fails", %{cwd: cwd} do
    conformant!(cwd)
    write!(cwd, "AGENTS.md", "# AGENTS.md\nnothing here\n")

    msgs = cwd |> FleetConformance.findings() |> Enum.map(&elem(&1, 1))
    assert Enum.any?(msgs, &(&1 =~ "does not mention the gate command"))
    assert Enum.any?(msgs, &(&1 =~ "does not cite ops_center_runtime/docs/quality-gate.md"))
    assert Enum.any?(msgs, &(&1 =~ "does not cite ops_center_runtime/docs/agent-workflow.md"))
  end

  test "a .githooks directory fails", %{cwd: cwd} do
    conformant!(cwd)
    write!(cwd, ".githooks/pre-commit", "#!/bin/sh")

    assert %{status: :error, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ ".githooks/ exists"
  end

  test "a tracked file backlog fails unless frozen by legacy_backlog", %{cwd: cwd} do
    # Arrange
    conformant!(cwd)
    track!(cwd, "BACKLOG.md")
    track!(cwd, "docs/backlog/history/B-001.md")

    # Act + Assert: both reported
    assert %{status: :error, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ "file backlog tracked: BACKLOG.md, docs/backlog/history/B-001.md"

    # Freezing docs/backlog/history leaves only BACKLOG.md
    conformant!(cwd, Map.put(@manifest, "legacy_backlog", ["docs/backlog/history/"]))
    assert %{output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ "file backlog tracked: BACKLOG.md —"
  end

  test "a tracked .claude/settings.local.json fails", %{cwd: cwd} do
    conformant!(cwd)
    track!(cwd, ".claude/settings.local.json")

    assert %{status: :error, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ ".claude/settings.local.json is tracked"
  end

  test "no fix_command is a warning, not a failure", %{cwd: cwd} do
    conformant!(cwd, update_in(@manifest, ["gate"], &Map.delete(&1, "fix_command")))

    assert %{status: :warning, output: out} = FleetConformance.run(cwd: cwd)
    assert out =~ "no gate.fix_command"
  end
end
