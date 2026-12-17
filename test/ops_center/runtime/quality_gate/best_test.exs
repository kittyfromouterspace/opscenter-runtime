defmodule OpsCenter.Runtime.QualityGate.BestTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.QualityGate.Best
  alias OpsCenter.Runtime.QualityGate.Steps

  describe "phases/1" do
    test "full gate is compile → dev_checks → test → security" do
      assert [compile: [_], dev_checks: _, test: [_], security: _] = Best.phases()
    end

    test "dev_checks carries the canonical denominator plus extras last" do
      steps = Best.dev_checks([MyExtra.Step])

      assert Steps.FleetConformance in steps
      assert Steps.Format in steps
      assert Steps.UnusedDeps in steps
      assert Steps.NoDebugOutput in steps
      assert Steps.NoUnsafeAtoms in steps
      assert Steps.SecretScan in steps
      assert Steps.LicenseCheck in steps
      assert Steps.Confidentiality in steps
      assert List.last(steps) == MyExtra.Step
    end

    test "security is deps.audit only unless phoenix: true" do
      assert Best.security() == [Steps.DepsAudit]
      assert Best.security([], phoenix: true) == [Steps.DepsAudit, Steps.Sobelow]
      assert [MyExtra.Step] |> Best.security(phoenix: true) |> List.last() == MyExtra.Step
    end

    test "precommit is compile+dev_checks, prepush is test+security" do
      assert Keyword.keys(Best.precommit_phases()) == [:compile, :dev_checks]
      assert Keyword.keys(Best.prepush_phases()) == [:test, :security]
    end
  end

  describe "standalone_steps/1" do
    test "covers the canonical steps incl. standalone-only history scan + coverage" do
      table = Best.standalone_steps()

      assert table["secret_scan"] == Steps.SecretScan
      assert table["secret_scan_history"] == Steps.SecretScanHistory
      assert table["confidentiality"] == Steps.Confidentiality
      assert table["coverage"] == Steps.Coverage
      assert table["license_check"] == Steps.LicenseCheck
      assert table["no_debug_output"] == Steps.NoDebugOutput
    end

    test "consumer extras merge over the canonical table" do
      table = Best.standalone_steps(%{"mine" => MyExtra.Step})
      assert table["mine"] == MyExtra.Step
      assert table["compile"] == Steps.Compile
    end
  end
end
