defmodule OpsCenter.Runtime.QualityGate.Steps.DepsAudit do
  @moduledoc """
  Quality gate step: `MIX_ENV=dev mix deps.audit`.

  Dev, not test: mix_audit is a dev-only dep, and a global MIX_ENV=test
  makes the task "could not be found" — which exits non-zero and reads as
  a real finding. Advisory ignores live in the consumer's `.check.exs`,
  honoured by the task's own config. Requires `{:mix_audit, only: [:dev]}`
  in the consumer's mix.exs; without it this step fails loudly (that
  failure is the point — a security scan that silently did not run reads
  exactly like one that found nothing).
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    Shell.run("mix", ["deps.audit"], cd: opts[:cwd], env: %{"MIX_ENV" => "dev"})
  end
end
