defmodule OpsCenter.Runtime.QualityGate.ReportTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.QualityGate.Report

  @sha "0123456789abcdef0123456789abcdef01234567"

  setup do
    tmp = Path.join(System.tmp_dir!(), "gate_report_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, %{log_dir: tmp}}
  end

  # A fake command runner: answers git/gh by the first args, and records
  # every call in the test process mailbox. Never shells out.
  defp fake_cmd(overrides \\ %{}) do
    test = self()

    fn cmd, args, _opts ->
      send(test, {:cmd, cmd, args})
      key = {cmd, Enum.take(args, 2)}

      Map.get_lazy(overrides, key, fn ->
        case key do
          {"git", ["rev-parse", "HEAD"]} -> {@sha <> "\n", 0}
          {"git", ["status", "--porcelain"]} -> {"", 0}
          {"git", ["branch", "-r"]} -> {"  origin/feat/x\n", 0}
          {"gh", ["api", "--method"]} -> {"{}", 0}
        end
      end)
    end
  end

  defp run_result(log_dir, status \\ :ok) do
    %{
      status: status,
      log_dir: log_dir,
      results: %{
        "compile" => %{status: :ok, output: "compiled", duration_ms: 1200},
        "graph_health" => %{status: :warning, output: "graph is stale\nrun fix", duration_ms: 3}
      }
    }
  end

  describe "write/2" do
    test "writes gate-report.json with sha, status and per-step entries", %{log_dir: log_dir} do
      # Arrange
      run = run_result(log_dir)

      # Act
      {:ok, file} = Report.write(run, repo: :my_app, cwd: log_dir, cmd: fake_cmd())

      # Assert
      report = file |> File.read!() |> Jason.decode!()
      assert report["schema"] == 1
      assert report["repo"] == "my_app"
      assert report["sha"] == @sha
      assert report["dirty"] == false
      assert report["status"] == "ok"

      assert [%{"name" => "compile", "duration_ms" => 1200, "summary" => nil}, health] = report["steps"]
      assert health["status"] == "warning"
      assert health["summary"] == "graph is stale\nrun fix"
      assert health["log"] == Path.join(log_dir, "latest-graph_health.log")
      assert report["cache"] == nil
    end

    test "carries the run's cache state", %{log_dir: log_dir} do
      run = Map.put(run_result(log_dir), :cache, %{"build" => "hit", "plt" => "built"})
      {:ok, file} = Report.write(run, repo: :my_app, cwd: log_dir, cmd: fake_cmd())

      assert %{"cache" => %{"build" => "hit", "plt" => "built"}} = file |> File.read!() |> Jason.decode!()
    end
  end

  describe "attest/2" do
    test "posts a success status for a clean, pushed HEAD", %{log_dir: log_dir} do
      # Arrange
      {:ok, _} = Report.write(run_result(log_dir), cwd: log_dir, cmd: fake_cmd())

      # Act
      result = Report.attest(log_dir, cwd: log_dir, cmd: fake_cmd())

      # Assert
      assert {:ok, "ops-center/quality-gate: success on 012345678"} = result
      assert_received {:cmd, "gh", args}
      assert "repos/{owner}/{repo}/statuses/#{@sha}" in args
      assert "state=success" in args
      assert "description=1 ok, 1 warning, 0 error, 0 skip" in args
    end

    test "posts failure for a failed gate", %{log_dir: log_dir} do
      {:ok, _} = Report.write(run_result(log_dir, :failed), cwd: log_dir, cmd: fake_cmd())

      assert {:ok, "ops-center/quality-gate: failure" <> _} = Report.attest(log_dir, cwd: log_dir, cmd: fake_cmd())
    end

    test "refuses a report from a dirty tree", %{log_dir: log_dir} do
      # Arrange
      dirty = fake_cmd(%{{"git", ["status", "--porcelain"]} => {" M lib/a.ex\n", 0}})
      {:ok, _} = Report.write(run_result(log_dir), cwd: log_dir, cmd: dirty)

      # Act
      result = Report.attest(log_dir, cwd: log_dir, cmd: fake_cmd())

      # Assert
      assert {:skip, "the gate ran on a dirty tree" <> _} = result
      refute_received {:cmd, "gh", _}
    end

    test "refuses when HEAD moved since the gate ran", %{log_dir: log_dir} do
      {:ok, _} = Report.write(run_result(log_dir), cwd: log_dir, cmd: fake_cmd())
      moved = fake_cmd(%{{"git", ["rev-parse", "HEAD"]} => {"fedcba9876\n", 0}})

      assert {:skip, "the report is for 012345678, HEAD is fedcba987" <> _} =
               Report.attest(log_dir, cwd: log_dir, cmd: moved)
    end

    test "refuses an unpushed commit and says to push first", %{log_dir: log_dir} do
      {:ok, _} = Report.write(run_result(log_dir), cwd: log_dir, cmd: fake_cmd())
      unpushed = fake_cmd(%{{"git", ["branch", "-r"]} => {"", 0}})

      assert {:skip, msg} = Report.attest(log_dir, cwd: log_dir, cmd: unpushed)
      assert msg =~ "push, then run scripts/quality.sh attest"
    end

    test "skips cleanly when no report exists", %{log_dir: log_dir} do
      assert {:skip, msg} = Report.attest(log_dir, cwd: log_dir, cmd: fake_cmd())
      assert msg =~ "run scripts/quality.sh gate first"
    end
  end
end
