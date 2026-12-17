defmodule OpsCenter.Runtime.QualityGateTest do
  @moduledoc """
  The shared quality gate runner: phased execution, compile-blocks,
  per-step logging, and the toolchain assertion.
  """

  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.QualityGate

  # --- test steps ---
  #
  # Step names are derived from the module name (Compile -> "compile"), so
  # each step that must be distinguishable gets its own module.

  alias OpsCenter.Runtime.QualityGate.Step

  defmodule CompileStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule FailingStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :error, output: "failed", error: :test_failure}
  end

  defmodule DevChecksStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule FormatStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule LintStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule SecurityStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule TestStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "passed"}
  end

  defmodule TestSetupStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "db prepared"}
  end

  defmodule FailingSetupStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :error, output: "setup failed", error: :db_down}
  end

  defmodule WarningStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :warning, output: "passed with warnings"}
  end

  defmodule FixingStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "checked"}

    @impl true
    def fix(opts) do
      File.write!(Path.join(opts[:cwd], "fixed.marker"), "repaired")
      %{status: :ok, output: "repaired fixed.marker"}
    end
  end

  defmodule RunOnlyStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "checked"}
  end

  defmodule CrashingFixStep do
    @moduledoc false
    @behaviour Step

    @impl true
    def run(_opts), do: %{status: :ok, output: "checked"}

    @impl true
    def fix(_opts), do: raise("boom")
  end

  # --- setup ---

  setup do
    tmp = Path.join(System.tmp_dir!(), "quality_gate_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn -> File.rm_rf!(tmp) end)

    {:ok, %{tmp: tmp, log_dir: Path.join(tmp, "logs"), cwd: tmp}}
  end

  describe "skip_if_failed" do
    test "a step declaring skip_if_failed is skipped when its dependency fails", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      phases = [
        compile: [CompileStep],
        dev_checks: [FailingSetupStep],
        tests: [{TestStep, [skip_if_failed: ["failing_setup_step"]]}, LintStep]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases,
          max_concurrency: 4
        )

      assert result.status == :failed
      # LintStep still ran; TestStep was skipped because the setup failed.
      assert result.results["lint_step"].status == :ok
      assert result.results["test_step"].status == :skip
      assert result.results["test_step"].output =~ "skipped"
    end

    test "a step declaring skip_if_failed runs normally when its dependency passes", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      phases = [
        compile: [CompileStep],
        dev_checks: [TestSetupStep],
        tests: [{TestStep, [skip_if_failed: ["test_setup_step"]]}]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases,
          max_concurrency: 4
        )

      assert result.status == :ok
      assert result.results["test_step"].status == :ok
    end

    test "a skipped step leaves no latest-<step>.log symlink behind", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      phases = [
        compile: [CompileStep],
        dev_checks: [FailingSetupStep],
        tests: [{TestStep, [skip_if_failed: ["failing_setup_step"]]}]
      ]

      QualityGate.run(:test, cwd: cwd, log_dir: log_dir, phases: phases, max_concurrency: 4)

      symlink = Path.join(log_dir, "latest-test_step.log")
      refute File.exists?(symlink)
    end
  end

  describe "warning steps" do
    test "a step returning :warning is reported but does not fail the gate", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      phases = [compile: [CompileStep], dev_checks: [WarningStep], tests: [TestStep]]

      result =
        QualityGate.run(:test, cwd: cwd, log_dir: log_dir, phases: phases, max_concurrency: 4)

      assert result.status == :ok
      assert result.results["warning_step"].status == :warning
      # Skipped phases were still run after a warning.
      assert result.results["test_step"].status == :ok
    end
  end

  describe "standalone single-step mode" do
    test "running a flat list of steps works without phases", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          steps: [CompileStep, TestStep],
          max_concurrency: 4
        )

      assert result.status == :ok
      assert result.results["compile_step"].status == :ok
      assert result.results["test_step"].status == :ok
    end
  end

  describe "run/2" do
    test "runs all phases and returns one result per step", %{cwd: cwd, log_dir: log_dir} do
      phases = [
        compile: [CompileStep],
        dev_checks: [DevChecksStep, FormatStep],
        tests: [TestStep]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases,
          max_concurrency: 2
        )

      assert result.status == :ok
      assert map_size(result.results) == 4
      assert result.results["compile_step"].status == :ok
      assert result.results["dev_checks_step"].status == :ok
      assert result.results["format_step"].status == :ok
      assert result.results["test_step"].status == :ok
    end

    test "compile failure blocks subsequent phases", %{cwd: cwd, log_dir: log_dir} do
      phases = [
        compile: [FailingStep],
        dev_checks: [DevChecksStep],
        tests: [TestStep]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases
        )

      # Only the compile step RAN; dev_checks and tests were skipped.
      assert map_size(result.results) == 3
      assert result.results["failing_step"].status == :error
      assert result.results["dev_checks_step"].status == :skip
      assert result.results["test_step"].status == :skip
      assert result.status == :failed
    end

    test "non-compile failures are reported without blocking later phases", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      phases = [
        compile: [CompileStep],
        dev_checks: [FailingStep],
        tests: [TestStep]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases
        )

      # The gate failed, but it still ran every later phase.
      assert result.status == :failed
      assert map_size(result.results) == 3
      assert result.results["failing_step"].status == :error
      assert result.results["test_step"].status == :ok
    end

    test "runs steps within a phase concurrently", %{cwd: cwd, log_dir: log_dir} do
      phases = [
        compile: [CompileStep],
        dev_checks: [DevChecksStep, FormatStep, LintStep, SecurityStep]
      ]

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: phases,
          max_concurrency: 4
        )

      assert result.status == :ok
      assert map_size(result.results) == 5
    end

    test "writes per-step logs with symlinks", %{cwd: cwd, log_dir: log_dir} do
      phases = [compile: [CompileStep]]

      QualityGate.run(:test,
        cwd: cwd,
        log_dir: log_dir,
        phases: phases
      )

      # A timestamped log file exists
      logs = Path.wildcard(Path.join(log_dir, "compile_step-*.log"))
      assert length(logs) == 1

      # The symlink points at it
      symlink = Path.join(log_dir, "latest-compile_step.log")
      assert File.exists?(symlink)
      assert File.read!(symlink) == "passed"
    end

    test "removes stale symlinks for steps that didn't run", %{cwd: cwd, log_dir: log_dir} do
      # First run: the step runs and creates its symlink.
      QualityGate.run(:test,
        cwd: cwd,
        log_dir: log_dir,
        phases: [compile: [DevChecksStep]]
      )

      symlink = Path.join(log_dir, "latest-dev_checks_step.log")
      assert File.exists?(symlink)

      # Second run: compile fails, so the dev_checks phase never runs — its
      # symlink from the previous run must not linger.
      QualityGate.run(:test,
        cwd: cwd,
        log_dir: log_dir,
        phases: [compile: [FailingStep], dev_checks: [DevChecksStep]]
      )

      refute File.exists?(symlink)
    end

    test "returns failed status when the toolchain mismatches", %{cwd: cwd, log_dir: log_dir} do
      # Write a .tool-versions that can't match.
      File.write!(Path.join(cwd, ".tool-versions"), "elixir 0.0.1\notp 00\n")

      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: [compile: [CompileStep]]
        )

      assert result.status == :failed
    end

    test "missing .tool-versions is fine", %{cwd: cwd, log_dir: log_dir} do
      result =
        QualityGate.run(:test,
          cwd: cwd,
          log_dir: log_dir,
          phases: [compile: [CompileStep]]
        )

      assert result.status == :ok
    end
  end

  describe "cache_state/3 (B-2321)" do
    defmodule DialyzerStep do
      @moduledoc false
      @behaviour Step

      @impl true
      def run(_opts), do: %{status: :ok, output: "passed"}
    end

    setup do
      prev = System.get_env("DIALYZER_PLT_DIR")
      System.delete_env("DIALYZER_PLT_DIR")
      on_exit(fn -> if prev, do: System.put_env("DIALYZER_PLT_DIR", prev) end)
      :ok
    end

    test "a bare checkout is cold, and a planned dialyzer step will build its PLT", %{cwd: cwd} do
      assert QualityGate.cache_state(cwd, :test, tests: [TestStep]) == %{"build" => "cold", "plt" => "n/a"}
      assert QualityGate.cache_state(cwd, :test, types: [DialyzerStep]) == %{"build" => "cold", "plt" => "built"}
    end

    test "compiled apps and an existing PLT are hits", %{cwd: cwd} do
      File.mkdir_p!(Path.join([cwd, "_build", "test", "lib", "some_app"]))
      File.mkdir_p!(Path.join([cwd, "priv", "plts"]))
      File.write!(Path.join([cwd, "priv", "plts", "dialyxir_x.plt"]), "")

      assert QualityGate.cache_state(cwd, :test, types: [DialyzerStep]) == %{"build" => "hit", "plt" => "hit"}
    end

    test "dialyxir's default PLT location counts", %{cwd: cwd} do
      File.mkdir_p!(Path.join([cwd, "_build", "dev"]))
      File.write!(Path.join([cwd, "_build", "dev", "dialyxir_erlang-28_deps-dev.plt"]), "")

      assert %{"plt" => "hit"} = QualityGate.cache_state(cwd, :test, types: [DialyzerStep])
    end

    test "run/2 snapshots the cache state before the steps run", %{cwd: cwd, log_dir: log_dir} do
      result = QualityGate.run(:test, cwd: cwd, log_dir: log_dir, phases: [compile: [CompileStep]])
      assert result.cache == %{"build" => "cold", "plt" => "n/a"}
    end
  end

  describe "assert_toolchain/1" do
    test "returns :ok when .tool-versions is missing", %{cwd: cwd} do
      assert QualityGate.assert_toolchain(cwd) == :ok
    end

    test "returns :ok when versions match", %{cwd: cwd} do
      actual = QualityGate.actual_toolchain()
      {_, erl} = List.keyfind(actual, "erlang", 0)
      {_, elixir} = List.keyfind(actual, "elixir", 0)

      File.write!(Path.join(cwd, ".tool-versions"), "elixir #{elixir}\notp #{erl}\n")

      assert QualityGate.assert_toolchain(cwd) == :ok
    end

    test "returns {:error, {:toolchain_mismatch, _}} when versions differ", %{cwd: cwd} do
      File.write!(Path.join(cwd, ".tool-versions"), "elixir 0.0.1\notp 00\n")

      assert {:error, {:toolchain_mismatch, _}} = QualityGate.assert_toolchain(cwd)
    end

    test "an elixir pin carrying an -otp-NN suffix matches the running version", %{cwd: cwd} do
      {_, elixir} = List.keyfind(QualityGate.actual_toolchain(), "elixir", 0)
      File.write!(Path.join(cwd, ".tool-versions"), "elixir #{elixir}-otp-28\n")

      assert QualityGate.assert_toolchain(cwd) == :ok
    end

    test "an erlang pin compares the MAJOR only", %{cwd: cwd} do
      {_, major} = List.keyfind(QualityGate.actual_toolchain(), "erlang", 0)
      File.write!(Path.join(cwd, ".tool-versions"), "erlang #{major}.99.99\n")

      assert QualityGate.assert_toolchain(cwd) == :ok
    end

    test "non-runtime entries (nodejs) are not checked", %{cwd: cwd} do
      {_, elixir} = List.keyfind(QualityGate.actual_toolchain(), "elixir", 0)
      {_, major} = List.keyfind(QualityGate.actual_toolchain(), "erlang", 0)
      File.write!(Path.join(cwd, ".tool-versions"), "elixir #{elixir}\nerlang #{major}\nnodejs 0.0.0\n")

      assert QualityGate.assert_toolchain(cwd) == :ok
    end
  end

  describe "default_phases/1" do
    test "is the same empty skeleton for any repo name (no built-in repo configs)" do
      for repo <- [:my_app, :other, :unknown] do
        phases = QualityGate.default_phases(repo)
        assert Keyword.keys(phases) == [:compile, :dev_checks, :security, :tests, :types]
        assert Enum.all?(phases, fn {_phase, steps} -> steps == [] end)
      end
    end
  end

  describe "fix/2" do
    test "runs fix/1, logs like a gate run, and reports the changed paths", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      {_, 0} = System.cmd("git", ["init", "-q"], cd: cwd)

      assert %{status: :ok, results: results, changed: changed} =
               QualityGate.fix(:test, cwd: cwd, log_dir: log_dir, steps: [FixingStep])

      assert results["fixing_step"].status == :ok
      assert results["fixing_step"].output =~ "repaired"
      assert Enum.any?(changed, &String.contains?(&1, "fixed.marker"))
      assert File.exists?(Path.join(log_dir, "latest-fixing_step.log"))
    end

    test "a step without fix/1 is skipped with a note, not a failure", %{
      cwd: cwd,
      log_dir: log_dir
    } do
      assert %{status: :ok, results: results} =
               QualityGate.fix(:test, cwd: cwd, log_dir: log_dir, steps: [RunOnlyStep])

      assert results["run_only_step"].status == :skip
      assert results["run_only_step"].output =~ "no fix/1"
    end

    test "a crashing fix fails the run", %{cwd: cwd, log_dir: log_dir} do
      assert %{status: :failed, results: results} =
               QualityGate.fix(:test, cwd: cwd, log_dir: log_dir, steps: [CrashingFixStep])

      assert results["crashing_fix_step"].status == :error
      assert results["crashing_fix_step"].error == :crashed
    end
  end

  describe "default_log_dir/1" do
    test "two checkouts get disjoint log dirs; one checkout a stable one", %{tmp: tmp} do
      # Arrange
      repo_a = Path.join(tmp, "my_app")
      repo_b = Path.join([tmp, "worktrees", "my_app"])

      # Act
      dir_a = QualityGate.default_log_dir(repo_a)
      dir_b = QualityGate.default_log_dir(repo_b)

      # Assert
      assert dir_a != dir_b
      assert dir_a == QualityGate.default_log_dir(repo_a <> "/")
      assert Path.basename(dir_a) =~ ~r/^my_app-[0-9a-f]{8}$/
      assert Path.dirname(dir_a) == Path.join(System.tmp_dir!(), "quality-gate")
    end

    test "run/2 without :log_dir logs under the checkout's default dir and returns it", %{cwd: cwd} do
      # Arrange
      expected = QualityGate.default_log_dir(cwd)
      on_exit(fn -> File.rm_rf!(expected) end)

      # Act
      result = QualityGate.run(:test, cwd: cwd, steps: [CompileStep])

      # Assert
      assert result.log_dir == expected
      assert File.exists?(Path.join(expected, "latest-compile_step.log"))
    end
  end

  describe "print_report/1" do
    import ExUnit.CaptureIO

    test "prints the log dir when the result carries one" do
      report = %{status: :ok, results: %{"compile" => %{status: :ok, output: ""}}, log_dir: "/tmp/qg/x"}

      out = capture_io(fn -> QualityGate.print_report(report) end)

      assert out =~ "logs: /tmp/qg/x/latest-<step>.log"
    end

    test "prints one marked line per step, output for warnings/errors, and the verdict" do
      report = %{
        status: :failed,
        results: %{
          "compile" => %{status: :ok, output: "fine"},
          "graph_health" => %{status: :warning, output: "WARN: stale"},
          "test" => %{status: :error, output: "1 failure", error: :test_failure},
          "dialyzer" => %{status: :skip, output: "skipped"}
        }
      }

      out = capture_io(fn -> QualityGate.print_report(report) end)

      assert out =~ "✓ compile"
      assert out =~ "⚠ graph_health"
      assert out =~ "WARN: stale"
      assert out =~ "✗ test"
      assert out =~ "1 failure"
      assert out =~ "↷ dialyzer"
      refute out =~ "skipped: dependency"
      assert out =~ "== FAILED =="
    end

    test "lists changed paths for a fix result" do
      report = %{
        status: :ok,
        results: %{"format" => %{status: :ok, output: "rewrote"}},
        changed: ["lib/a.ex", "lib/b.ex"]
      }

      out = capture_io(fn -> QualityGate.print_report(report) end)
      assert out =~ "changed: lib/a.ex, lib/b.ex"
      assert out =~ "== OK =="
    end
  end
end
