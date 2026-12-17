defmodule OpsCenter.Runtime.QualityGate.Steps.Format do
  @moduledoc """
  Quality gate step: apply `mix format`.

  The gate APPLIES formatting rather than only checking it — a mechanical
  rewrite is not worth a red gate. The step fails only if `mix format`
  itself errors (a syntax error is a real problem); when the check pass
  found unformatted files, the result is `:ok` with the rewritten paths
  listed, and those changes are in the working tree to commit.

  (Distilled from ops_center's Format step, the fleet's most-developed
  version of this idea.)
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    check = Shell.run("mix", ["format", "--check-formatted"], cd: opts[:cwd])
    applied = Shell.run("mix", ["format"], cd: opts[:cwd])

    cond do
      applied.status == :error ->
        Map.put(applied, :output, applied.output <> "\n--- check output ---\n" <> check.output)

      unformatted?(check.output) == [] ->
        %{status: :ok, output: "Already formatted.", error: nil}

      true ->
        %{
          status: :ok,
          output:
            "Formatter rewrote:\n" <>
              Enum.map_join(unformatted?(check.output), "\n", &("  " <> &1)) <>
              "\n\nThese changes are in your working tree — commit them with your change.",
          error: nil
        }
    end
  end

  # The check pass already applies formatting, so fixing is the same work
  # under the explicit name.
  @impl true
  def fix(opts), do: run(opts)

  defp unformatted?(output) do
    output
    |> String.replace("\e[", "\x1b[")
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, "/"))
  end
end
