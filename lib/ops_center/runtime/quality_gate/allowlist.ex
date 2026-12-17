defmodule OpsCenter.Runtime.QualityGate.Allowlist do
  @moduledoc """
  The allowlist ratchet: track existing quality debt by file, and only
  fail on *new* violations.

  The allowlist is a file (default `config/quality_allowlist.txt`)
  with one entry per line:

      # comment
      step_name:file/path.ex
      step_name:file/path.ex:42

  A violation is `{step, file, line?}`. `check/3` returns `:ok` when the
  violation is already known (in the allowlist) or `:new` when it is a
  new violation that should fail the gate. `update/1` re-seeds the
  allowlist from the current set of violations (run after cleanup).

  The allowlist is the same data structure our agent-side `Fitness` layer
  needs for known-debt tracking — the agent's fitness function should
  distinguish NEW failures from known failures, exactly as the gate
  distinguishes new code debt from existing debt.

  ## Storage

  Plain text, one entry per line, `#` comments. The file is the source of
  truth; there is no database. This keeps the allowlist diff-able in git
  (you can see exactly what debt was added or retired in a PR).
  """

  @typedoc "A single violation: step, file, optional line."
  @type violation :: {step :: binary(), file :: binary(), line :: non_neg_integer() | nil}

  @default_path "config/quality_allowlist.txt"

  @doc """
  Check whether a violation is new (should fail) or known (tolerated).

  Returns `:new` or `:known`. The allowlist is read from `path` (default
  `config/quality_allowlist.txt`).
  """
  @spec check(violation(), keyword()) :: :new | :known
  def check({step, file, line}, opts \\ []) do
    path = Keyword.get(opts, :path, @default_path)
    known = load(path: path)

    if {step, file, line} in known or {step, file, nil} in known do
      :known
    else
      :new
    end
  end

  @doc """
  Record a violation into the allowlist (mark it as known debt).

  Appends if not present. Returns `:ok`.
  """
  @spec record(violation(), keyword()) :: :ok
  def record({step, file, line}, opts \\ []) do
    path = Keyword.get(opts, :path, @default_path)
    entry = format_entry({step, file, line})

    if entry in read_entries(path) do
      :ok
    else
      File.mkdir_p!(Path.dirname(path))
      File.write(path, entry <> "\n", [:append])
      :ok
    end
  end

  @doc """
  Re-seed the allowlist from a list of violations (run after cleanup).

  Replaces the entire file. Returns `:ok`.
  """
  @spec update([violation()], keyword()) :: :ok
  def update(violations, opts \\ []) when is_list(violations) do
    path = Keyword.get(opts, :path, @default_path)

    entries =
      violations
      |> Enum.uniq()
      |> Enum.map(&format_entry/1)
      |> Enum.sort()

    File.mkdir_p!(Path.dirname(path))
    File.write(path, Enum.join(entries, "\n") <> "\n")
    :ok
  end

  @doc """
  Load a plain (TAB-separated) allowlist file: `<category>\\t<path>` lines.

  An older on-disk format that predates the shared `step:path` form; kept
  so repos using it need not churn the file's history.
  Returns `[{category, path}]`. Missing file → `[]`.
  """
  @spec load_plain(Path.t()) :: [{binary(), binary()}]
  def load_plain(path) do
    if File.exists?(path) do
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
      |> Enum.map(fn line ->
        case String.split(line, "\t", trim: true) do
          [category, file] -> {category, file}
          [line] -> {line, ""}
        end
      end)
    else
      []
    end
  end

  @doc """
  Write a plain (TAB-separated) allowlist file: `<category>\\t<path>` lines.

  The counterpart of `load_plain/1`, for a repo's own "update allowlist"
  step.
  """
  @spec write_plain(Path.t(), [{binary(), binary()}]) :: :ok
  def write_plain(path, entries) do
    body =
      [
        "# Quality allowlist",
        "#",
        "# Format: <category><TAB><path>",
        "# Regenerate after intentional cleanup with:",
        "#   scripts/quality.sh update_allowlist",
        "#",
        "# Tracks current debt by file. New violating files fail the gate.",
        "# Shrinking this file is always welcome; growing it needs a reason.",
        ""
      ] ++ Enum.map(entries, fn {category, file} -> category <> "\t" <> file end)

    File.mkdir_p!(Path.dirname(path))
    File.write(path, Enum.join(body, "\n") <> "\n")
  end

  @doc """
  Load all violations from the allowlist file.

  Returns a list of `{step, file, line}` tuples. Missing file → `[]`.
  """
  @spec load(keyword()) :: [violation()]
  def load(opts \\ []) do
    path = Keyword.get(opts, :path, @default_path)

    path
    |> read_entries()
    |> Enum.map(&parse_entry/1)
  end

  # --- helpers ---

  defp read_entries(path) do
    if File.exists?(path) do
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    else
      []
    end
  end

  defp format_entry({step, file, nil}), do: "#{step}:#{file}"
  defp format_entry({step, file, line}), do: "#{step}:#{file}:#{line}"

  defp parse_entry(entry) do
    case String.split(entry, ":") do
      [step, file] -> {step, file, nil}
      [step, file, line] -> {step, file, String.to_integer(line)}
      _ -> {entry, "", nil}
    end
  end
end
