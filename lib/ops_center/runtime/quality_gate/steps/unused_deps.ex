defmodule OpsCenter.Runtime.QualityGate.Steps.UnusedDeps do
  @moduledoc """
  Quality gate step: `mix deps.unlock --unused`.

  A dependency in mix.exs that nothing uses is drift — it pins versions,
  costs compile time, and hides the real dependency graph. Built into
  Mix; no extra dependency needed. The step prunes the lockfile in the
  working tree (commit the result) rather than only reporting.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    Shell.run("mix", ["deps.unlock", "--unused"], cd: opts[:cwd])
  end
end
