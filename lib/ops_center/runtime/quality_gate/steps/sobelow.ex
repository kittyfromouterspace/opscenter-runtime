defmodule OpsCenter.Runtime.QualityGate.Steps.Sobelow do
  @moduledoc """
  Quality gate step: `MIX_ENV=dev mix sobelow --exit --skip`.

  Dev for the same reason as `DepsAudit`: sobelow is a dev-only dep.
  Phoenix-facing repos only (it scans controllers/templates); headless
  OTP apps should not wire this step.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    Shell.run("mix", ["sobelow", "--exit", "--skip"],
      cd: opts[:cwd],
      env: %{"MIX_ENV" => "dev"}
    )
  end
end
