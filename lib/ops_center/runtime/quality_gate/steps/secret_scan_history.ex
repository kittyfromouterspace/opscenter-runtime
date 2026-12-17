defmodule OpsCenter.Runtime.QualityGate.Steps.SecretScanHistory do
  @moduledoc """
  Standalone (NOT in the gate by default) step: gitleaks over every
  commit on every ref (`git log -p --all --full-history`).

  History scans stay out of the gate because history cannot be fixed by
  the commit being gated: a credential committed long ago stays in
  history whatever this branch does, so it would make every gate red
  until history is rewritten or the finding reviewed. Run it after
  rotating a credential, before making a repo more widely readable
  (public release, contractor access, due diligence), or when
  `.gitleaksignore` changes.

  A finding is resolved by rotating the credential and then either
  rewriting history or adding its fingerprint to `.gitleaksignore` with
  the reason (rotated / decommissioned / synthetic fixture) — never by
  allowlisting a live secret. Same refusals as `SecretScan` (no binary,
  no config).
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell
  alias OpsCenter.Runtime.QualityGate.Steps.Gitleaks

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    with :ok <- Gitleaks.preflight(root) do
      Shell.run(
        "gitleaks",
        ["git", root, "--log-opts=--all --full-history" | Gitleaks.common_args(root)],
        cd: root
      )
    end
  end
end
