defmodule OpsCenter.Runtime.QualityGate.Steps.SecretScan do
  @moduledoc """
  Quality gate step: gitleaks over the TRACKED working tree.

  Scans what `git ls-files` lists, as it is on disk now (uncommitted
  edits included) — and nothing else. Untracked local files (`.env`,
  local credential copies, build output) are never read, so a
  developer's real local credentials cannot turn the gate red, and a
  file becomes visible to the scan exactly when it becomes visible to
  git.

  How: tracked files are hard-linked (copied when a link is not
  possible) into a scratch directory and `gitleaks dir .` runs there,
  so reported paths — and path-scoped allowlists in `.gitleaks.toml` —
  are repo-relative. `gitleaks dir` on the checkout itself would read
  every untracked file; `gitleaks git` reads commits, not the tree.

  Fails, rather than passing, when gitleaks or `.gitleaks.toml` is
  missing (`Steps.Gitleaks`) or when there is nothing to scan (not a
  git checkout, `git ls-files` failed or listed no regular files).

  In the gate (`dev_checks`) wherever wired. Whole-history scanning is
  the standalone `SecretScanHistory` step.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell
  alias OpsCenter.Runtime.QualityGate.Steps.Gitleaks

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    with :ok <- Gitleaks.preflight(root),
         {:ok, files} <- tracked_files(root) do
      scratch =
        Path.join(System.tmp_dir!(), "runtime_secret_scan_#{System.unique_integer([:positive])}")

      try do
        Enum.each(files, &mirror(root, scratch, &1))

        "gitleaks"
        |> Shell.run(["dir", "." | Gitleaks.common_args(root)], cd: scratch)
        |> Map.update!(:output, &(&1 <> "\n#{length(files)} tracked files scanned"))
      after
        File.rm_rf(scratch)
      end
    end
  end

  @doc """
  The tracked regular files under `root` (repo-relative paths).

  An error step result when git fails or lists nothing — never
  `{:ok, []}`. Symlinks and files deleted in the working tree are left
  out: a symlink's target is either tracked itself or outside the repo,
  and reading through it here would scan outside the tracked set.
  """
  @spec tracked_files(Path.t()) ::
          {:ok, [Path.t(), ...]} | OpsCenter.Runtime.QualityGate.Step.result()
  def tracked_files(root) do
    case System.cmd("git", ["ls-files", "-z", "--cached"], cd: root, stderr_to_stdout: true) do
      {out, 0} ->
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.filter(&regular?(Path.join(root, &1)))
        |> case do
          [] -> nothing_to_scan("git ls-files listed no regular files in #{root}")
          files -> {:ok, files}
        end

      {out, code} ->
        nothing_to_scan("git ls-files failed (exit #{code}) in #{root}: #{String.trim(out)}")
    end
  end

  defp nothing_to_scan(reason) do
    %{
      status: :error,
      output: "FAIL: nothing to scan — #{reason}",
      error: :nothing_to_scan
    }
  end

  defp regular?(path) do
    File.regular?(path) and not match?({:ok, _}, File.read_link(path))
  end

  defp mirror(root, scratch, rel) do
    src = Path.join(root, rel)
    dst = Path.join(scratch, rel)
    File.mkdir_p!(Path.dirname(dst))

    # Hard-link when possible (cheap on large trees), copy otherwise.
    # :file.make_link/2 is the portable primitive (File.link/2 is not
    # available on every Elixir version).
    case :file.make_link(String.to_charlist(src), String.to_charlist(dst)) do
      :ok -> :ok
      {:error, _} -> File.cp!(src, dst)
    end
  end
end
