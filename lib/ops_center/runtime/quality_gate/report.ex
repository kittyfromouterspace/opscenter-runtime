defmodule OpsCenter.Runtime.QualityGate.Report do
  @moduledoc """
  The gate's machine-readable verdict, and its attestation on the commit.

  The text report (`OpsCenter.Runtime.QualityGate.print_report/1`) is for the
  developer at the terminal. This module is for everything else — an agent
  deciding whether a commit is safe to merge must not scrape logs.

  ## gate-report.json

  `write/2` writes `gate-report.json` into the run's log dir:

      {
        "schema": 1,
        "repo": "my_app",
        "sha": "354aae38b…",          // HEAD when the gate ran
        "dirty": false,               // uncommitted changes in the tree?
        "generated_at": "2026-10-13T13:20:00Z",
        "toolchain": {"elixir": "1.19.5", "erlang": "28"},
        "status": "ok",               // "ok" | "failed"
        "log_dir": "/tmp/quality-gate/my_app-1a2b3c4d",
        "cache": {"build": "hit", "plt": "built"},  // caches at start (B-2321)
        "steps": [
          {"name": "compile", "status": "ok", "duration_ms": 41230,
           "log": "…/latest-compile.log", "summary": null},
          {"name": "graph_health", "status": "warning", "duration_ms": 12,
           "log": "…/latest-graph_health.log", "summary": "graph is older than the code…"}
        ]
      }

  `summary` is the first lines of a non-ok step's output (capped), so a
  reader sees why without opening the log.

  ## Attestation

  `attest/2` turns a report into a GitHub commit status — context
  `ops-center/quality-gate` on the report's SHA — so anything that reads commit
  statuses (the coding agent's AutoMerge, a PR page) can see that the repo's own
  gate ran on exactly that commit. It refuses to attest anything it cannot
  vouch for:

    * a report from a dirty tree (the gate did not check the commit);
    * a report whose SHA is not HEAD (the gate checked an older commit);
    * a SHA that is not on any remote branch yet (GitHub rejects statuses
      for unknown commits — push, then `scripts/quality.sh attest`).

  Those cases return `{:skip, reason}`; the wrapper prints the reason and
  keeps the gate's own exit code.
  """

  @schema 1
  @context "ops-center/quality-gate"
  @summary_lines 5
  @summary_bytes 600

  @typedoc "What attest/2 did."
  @type attest_result :: {:ok, binary()} | {:skip, binary()} | {:error, binary()}

  @typedoc "Runs an external command: `(cmd, args, opts) -> {output, exit_code}`."
  @type cmd_fun :: (binary(), [binary()], keyword() -> {binary(), non_neg_integer()})

  @doc "The status context the gate posts (`ops-center/quality-gate`)."
  @spec context() :: binary()
  def context, do: @context

  @doc "Path of the report inside a log dir."
  @spec path(Path.t()) :: Path.t()
  def path(log_dir), do: Path.join(log_dir, "gate-report.json")

  @doc """
  Build the report map for a `QualityGate.run/2` result.

  Options:
    * `:repo` — repo name (default: basename of `:cwd`)
    * `:cwd` — the checkout (default: `File.cwd!()`)
    * `:cmd` — command runner (default: `System.cmd/3`; tests inject one)
  """
  @spec build(map(), keyword()) :: map()
  def build(%{status: status, results: results} = run, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    cmd = Keyword.get(opts, :cmd, &System.cmd/3)
    log_dir = Map.get(run, :log_dir)

    %{
      "schema" => @schema,
      "repo" => opts |> Keyword.get(:repo, Path.basename(Path.expand(cwd))) |> to_string(),
      "sha" => head_sha(cwd, cmd),
      "dirty" => dirty?(cwd, cmd),
      "generated_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "toolchain" => Map.new(OpsCenter.Runtime.QualityGate.actual_toolchain()),
      "status" => to_string(status),
      "log_dir" => log_dir,
      "cache" => Map.get(run, :cache),
      "steps" =>
        results
        |> Enum.sort_by(fn {name, _} -> name end)
        |> Enum.map(fn {name, result} -> step_entry(name, result, log_dir) end)
    }
  end

  @doc """
  Build the report for `run` and write it to `gate-report.json` in the
  run's log dir. Returns `{:ok, path}`. Same options as `build/2`.
  """
  @spec write(map(), keyword()) :: {:ok, Path.t()}
  def write(%{log_dir: log_dir} = run, opts \\ []) when is_binary(log_dir) do
    report = build(run, opts)
    File.mkdir_p!(log_dir)
    file = path(log_dir)
    File.write!(file, Jason.encode_to_iodata!(report, pretty: true))
    {:ok, file}
  end

  @doc "Read a report written by `write/2`."
  @spec read(Path.t()) :: {:ok, map()} | {:error, binary()}
  def read(log_dir) do
    file = path(log_dir)

    with {:ok, body} <- File.read(file),
         {:ok, report} <- Jason.decode(body) do
      {:ok, report}
    else
      {:error, %Jason.DecodeError{} = e} -> {:error, "#{file}: #{Exception.message(e)}"}
      {:error, reason} -> {:error, "#{file}: #{inspect(reason)} — run scripts/quality.sh gate first"}
    end
  end

  @doc """
  Post the report in `log_dir` as the `ops-center/quality-gate` commit status on
  its SHA, through `gh api`. See the moduledoc for the refusals.

  Options:
    * `:cwd` — the checkout (default: `File.cwd!()`)
    * `:cmd` — command runner (default: `System.cmd/3`)
  """
  @spec attest(Path.t(), keyword()) :: attest_result()
  def attest(log_dir, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    cmd = Keyword.get(opts, :cmd, &System.cmd/3)

    with {:ok, report} <- read_for_attest(log_dir),
         :ok <- check_clean(report),
         :ok <- check_head(report, cwd, cmd),
         :ok <- check_pushed(report, cwd, cmd) do
      post_status(report, cwd, cmd)
    end
  end

  # --- attest checks ---

  defp read_for_attest(log_dir) do
    case read(log_dir) do
      {:ok, report} -> {:ok, report}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp check_clean(%{"dirty" => true}), do: {:skip, "the gate ran on a dirty tree — commit, re-run the gate, then attest"}

  defp check_clean(_report), do: :ok

  defp check_head(%{"sha" => sha}, cwd, cmd) do
    case head_sha(cwd, cmd) do
      ^sha when is_binary(sha) -> :ok
      nil -> {:skip, "not a git checkout — nothing to attest"}
      head -> {:skip, "the report is for #{short(sha)}, HEAD is #{short(head)} — re-run the gate"}
    end
  end

  defp check_pushed(%{"sha" => sha}, cwd, cmd) do
    case cmd.("git", ["branch", "-r", "--contains", sha], cd: cwd, stderr_to_stdout: true) do
      {out, 0} ->
        if String.trim(out) == "",
          do: {:skip, "#{short(sha)} is not on a remote branch yet — push, then run scripts/quality.sh attest"},
          else: :ok

      {out, _} ->
        {:skip, "could not check whether #{short(sha)} is pushed: #{String.trim(out)}"}
    end
  end

  defp post_status(%{"sha" => sha, "status" => status} = report, cwd, cmd) do
    state = if status == "ok", do: "success", else: "failure"

    args = [
      "api",
      "--method",
      "POST",
      "repos/{owner}/{repo}/statuses/#{sha}",
      "-f",
      "state=#{state}",
      "-f",
      "context=#{@context}",
      "-f",
      "description=#{description(report)}"
    ]

    try do
      case cmd.("gh", args, cd: cwd, stderr_to_stdout: true) do
        {_out, 0} -> {:ok, "#{@context}: #{state} on #{short(sha)}"}
        {out, _} -> {:error, "gh api failed: #{String.trim(out)}"}
      end
    rescue
      ErlangError -> {:skip, "gh is not installed — cannot post the commit status"}
    end
  end

  # GitHub caps a status description at 140 characters.
  defp description(%{"steps" => steps}) do
    counts = Enum.frequencies_by(steps, & &1["status"])

    ["ok", "warning", "error", "skip"]
    |> Enum.map_join(", ", &"#{Map.get(counts, &1, 0)} #{&1}")
    |> String.slice(0, 140)
  end

  # --- report helpers ---

  defp step_entry(name, result, log_dir) do
    %{
      "name" => name,
      "status" => to_string(result.status),
      "duration_ms" => Map.get(result, :duration_ms),
      "log" => log_dir && Path.join(log_dir, "latest-#{name}.log"),
      "summary" => summary(result)
    }
  end

  defp summary(%{status: status, output: output}) when status in [:error, :warning] and is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.take(@summary_lines)
    |> Enum.join("\n")
    |> String.slice(0, @summary_bytes)
  end

  defp summary(_result), do: nil

  defp head_sha(cwd, cmd) do
    case cmd.("git", ["rev-parse", "HEAD"], cd: cwd, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> nil
    end
  end

  defp dirty?(cwd, cmd) do
    case cmd.("git", ["status", "--porcelain"], cd: cwd, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out) != ""
      _ -> true
    end
  end

  defp short(sha) when is_binary(sha), do: String.slice(sha, 0, 9)
  defp short(_sha), do: "?"
end
