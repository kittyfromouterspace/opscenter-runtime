defmodule OpsCenter.Runtime.QualityGate.AuditorTest do
  @moduledoc """
  The Discharge Nurse: audits the gate's own run. Missing steps, verdict
  mismatches, outputless failures, and silent successes from
  strict-audited steps.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.QualityGate
  alias OpsCenter.Runtime.QualityGate.Auditor
  alias OpsCenter.Runtime.QualityGate.Step

  defmodule CompileStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "compiled 1 file"}
  end

  defmodule TestStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "42 tests, 0 failures"}
  end

  defmodule MuteStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: ""}
  end

  defmodule FailingStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :error, output: ""}
  end

  setup do
    tmp = Path.join(System.tmp_dir!(), "qg_audit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, %{cwd: tmp, log_dir: Path.join(tmp, "logs")}}
  end

  describe "run/2 with :auditor" do
    test "a clean run audits clean and stays green", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          auditor: Auditor,
          phases: [compile: [CompileStep], tests: [TestStep]]
        )

      assert result.status == :ok
      assert result.results["auditor"].status == :ok
      assert result.results["auditor"].output =~ "no findings"
      assert File.exists?(Path.join(log_dir, "latest-auditor.log"))
    end

    test "a strict step passing with no output fails the gate", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          auditor: Auditor,
          phases: [
            compile: [CompileStep],
            tests: [{MuteStep, audit: :strict}]
          ]
        )

      assert result.status == :failed
      assert result.results["auditor"].status == :error
      assert result.results["auditor"].output =~ "silent_step"
      assert result.results["auditor"].output =~ "mute_step"
    end

    test "a non-strict step passing with no output is NOT a finding", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      # `mix compile` on a warm build prints nothing — failing that would
      # make the auditor a false-positive generator.
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          auditor: Auditor,
          phases: [compile: [CompileStep], tests: [MuteStep]]
        )

      assert result.status == :ok
      assert result.results["auditor"].status == :ok
    end

    test "an error step with no output produces a warning finding", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          auditor: Auditor,
          phases: [compile: [FailingStep]]
        )

      assert result.status == :failed
      assert result.results["auditor"].output =~ "unhandled_error"
      # The warning alone does not change the verdict (the :error row did).
      assert result.results["auditor"].status == :warning
    end

    test "the skipped steps after a red compile are present, not missing", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          auditor: Auditor,
          phases: [compile: [FailingStep], tests: [TestStep]]
        )

      # Every step has a row; the auditor must not invent a missing-step
      # finding for the phase the runner deliberately skipped.
      refute result.results["auditor"].output =~ "missing_step"
    end

    test "no :auditor option means no audit row (default off)", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: [compile: [CompileStep]]
        )

      refute Map.has_key?(result.results, "auditor")
    end
  end

  describe "audit/3 directly" do
    test "a planned step with no result row is a missing_step finding" do
      findings = Auditor.audit([CompileStep, TestStep], %{"compile_step" => %{status: :ok, output: "x"}})

      assert [finding] = findings
      assert finding.kind == :missing_step
      assert finding.severity == :error
      assert finding.step == "test_step"
    end

    test "a green verdict over a red row is a verdict_mismatch finding" do
      results = %{"compile_step" => %{status: :error, output: "boom"}}

      findings = Auditor.audit([CompileStep], results, reported_status: :ok)

      assert Enum.any?(findings, &(&1.kind == :verdict_mismatch))
    end

    test "a clean result map produces no findings" do
      results = %{"compile_step" => %{status: :ok, output: "compiled"}}
      assert Auditor.audit([CompileStep], results) == []
    end

    test "skip rows satisfy presence — a skipped step is not missing" do
      results = %{
        "compile_step" => %{status: :ok, output: "ok"},
        "test_step" => %{status: :skip, output: "skipped: compile failed"}
      }

      assert Auditor.audit([CompileStep, TestStep], results) == []
    end
  end
end
