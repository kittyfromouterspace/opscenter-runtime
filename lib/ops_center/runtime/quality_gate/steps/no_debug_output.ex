defmodule OpsCenter.Runtime.QualityGate.Steps.NoDebugOutput do
  @moduledoc """
  Quality gate step: no `IO.inspect` / `IO.puts` / `dbg()` in production
  code. Production code logs through Logger.

  Ratchet via `config/quality_allowlist.txt` (category
  `no_debug_output`): files already carrying legitimate CLI-style output
  (operator release tasks and the like) are listed once and tolerated;
  a violation in a NEW file fails. Pass `roots: [...]` in step opts to
  narrow the scan (e.g. exclude `lib/mix/tasks`).
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Steps.Grep

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    case Grep.scan(root, ~r/IO\.inspect|IO\.puts|dbg\(/, "no_debug_output", roots: Keyword.get(opts, :roots, ["lib"])) do
      :ok ->
        %{status: :ok, output: "OK: no debug output in production code", error: nil}

      {:error, hits} ->
        %{
          status: :error,
          output:
            Enum.join(hits, "\n") <>
              "\nFAIL: debug output (use Logger) in files not covered by config/quality_allowlist.txt\n" <>
              "      Fix them, or record intentional debt in the allowlist with a reason.",
          error: {:debug_output, length(hits)}
        }
    end
  end
end
