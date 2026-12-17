defmodule OpsCenter.Runtime.QualityGate.Steps.Coverage do
  @moduledoc """
  Standalone (NOT in the default gate) step: tests with a coverage
  report (`mix coveralls --exclude integration`). Informational — run it
  deliberately via `scripts/quality.sh coverage` where the consumer has
  the excoveralls dep; without that dep this step skips rather than
  failing (a missing optional tool is not a code defect).

  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    result =
      Shell.run("mix", ["coveralls", "--exclude", "integration"],
        cd: opts[:cwd],
        env: %{"MIX_ENV" => "test"}
      )

    if String.contains?(result.output, "could not be found") and
         String.contains?(result.output, "coveralls") do
      %{status: :skip, output: "excoveralls not a dependency in this repo — coverage skipped", error: nil}
    else
      result
    end
  end
end
