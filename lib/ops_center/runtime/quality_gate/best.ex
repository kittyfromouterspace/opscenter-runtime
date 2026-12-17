defmodule OpsCenter.Runtime.QualityGate.Best do
  @moduledoc """
  The shared gate composition: steps that apply mechanically to every
  repo shape (see `docs/quality-gate.md` in this repo for each step and
  why it is here).

  Consumers keep their own phase layout and step wiring (repo-specific
  steps like `AshCodegen`, `LintRunbooks`, `MigrationsStaged` stay
  local); this module is the shared denominator they compose from:

      # in a consumer's QualityGate module
      def phases do
        OpsCenter.Runtime.QualityGate.Best.phases(
          dev_checks: [MyApp.Steps.AshCodegen],
          security: [MyApp.Steps.FalcoCheck],
          phoenix: true
        )
      end

  ## The denominator

  * **precommit** (fast, before committing): compile (blocking alone) +
    dev_checks — repo conformance (skips without a manifest), format
    (applying), unused deps, no-debug-output, no-unsafe-atoms, secret scan
    (tracked tree), confidentiality, license check — plus the caller's repo-specific dev steps.
  * **prepush** (slow, before pushing): the full test suite alone, then
    security — deps.audit always, sobelow for Phoenix apps — plus the
    caller's repo-specific security steps.
  * **standalone-only**: `secret_scan_history` (whole-history gitleaks;
    history findings can't be fixed by the gated commit, so they must
    never redden the gate) and `coverage` (informational).

  Deliberately NOT in the denominator: credo (style choice; the
  compile/format/grep ratchets cover its high-value signal), dialyzer (slow and memory-heavy — opt-in per repo in a
  `:types` phase), and layer-boundary checks (real, but the rules are
  per-repo scripts by nature; pattern documented in docs/quality-gate.md).
  """

  alias OpsCenter.Runtime.QualityGate.Steps.Compile
  alias OpsCenter.Runtime.QualityGate.Steps.Confidentiality
  alias OpsCenter.Runtime.QualityGate.Steps.DepsAudit
  alias OpsCenter.Runtime.QualityGate.Steps.FleetConformance
  alias OpsCenter.Runtime.QualityGate.Steps.Format
  alias OpsCenter.Runtime.QualityGate.Steps.LicenseCheck
  alias OpsCenter.Runtime.QualityGate.Steps.NoDebugOutput
  alias OpsCenter.Runtime.QualityGate.Steps.NoUnsafeAtoms
  alias OpsCenter.Runtime.QualityGate.Steps.SecretScan
  alias OpsCenter.Runtime.QualityGate.Steps.SecretScanHistory
  alias OpsCenter.Runtime.QualityGate.Steps.Sobelow
  alias OpsCenter.Runtime.QualityGate.Steps.Test
  alias OpsCenter.Runtime.QualityGate.Steps.UnusedDeps

  @doc "The canonical dev_checks list, with repo-specific steps appended."
  @spec dev_checks([module()]) :: [module()]
  def dev_checks(extra \\ []) do
    [
      FleetConformance,
      Format,
      UnusedDeps,
      NoDebugOutput,
      NoUnsafeAtoms,
      SecretScan,
      Confidentiality,
      LicenseCheck
    ] ++ extra
  end

  @doc """
  The canonical security list: deps.audit always; sobelow when
  `phoenix: true`. Repo-specific security steps appended.
  """
  @spec security([module()], keyword()) :: [module()]
  def security(extra \\ [], opts \\ []) do
    phoenix = if Keyword.get(opts, :phoenix, false), do: [Sobelow], else: []
    [DepsAudit] ++ phoenix ++ extra
  end

  @doc "Full gate phases: compile → dev_checks → test → security."
  @spec phases(keyword()) :: keyword()
  def phases(opts \\ []) do
    [
      compile: [Compile],
      dev_checks: dev_checks(Keyword.get(opts, :dev_checks, [])),
      test: [Test],
      security: security(Keyword.get(opts, :security, []), phoenix: Keyword.get(opts, :phoenix, false))
    ]
  end

  @doc "Fast profile: compile + dev_checks."
  @spec precommit_phases(keyword()) :: keyword()
  def precommit_phases(opts \\ []) do
    [
      compile: [Compile],
      dev_checks: dev_checks(Keyword.get(opts, :dev_checks, []))
    ]
  end

  @doc "Slow profile: test alone, then security."
  @spec prepush_phases(keyword()) :: keyword()
  def prepush_phases(opts \\ []) do
    [
      test: [Test],
      security: security(Keyword.get(opts, :security, []), phoenix: Keyword.get(opts, :phoenix, false))
    ]
  end

  @doc """
  Standalone step table (`scripts/quality.sh <step>`): every canonical
  step, including the standalone-only history scan and coverage.
  Merge a consumer's own steps over this map.
  """
  @spec standalone_steps(%{optional(binary()) => module()}) :: %{optional(binary()) => module()}
  def standalone_steps(extra \\ %{}) do
    Map.merge(
      %{
        "compile" => Compile,
        "format" => Format,
        "unused_deps" => UnusedDeps,
        "no_debug_output" => NoDebugOutput,
        "no_unsafe_atoms" => NoUnsafeAtoms,
        "secret_scan" => SecretScan,
        "secret_scan_history" => SecretScanHistory,
        "confidentiality" => Confidentiality,
        "license_check" => LicenseCheck,
        "coverage" => OpsCenter.Runtime.QualityGate.Steps.Coverage,
        "deps.audit" => DepsAudit,
        "sobelow" => Sobelow,
        "test" => Test,
        "fleet_conformance" => FleetConformance
      },
      extra
    )
  end
end
