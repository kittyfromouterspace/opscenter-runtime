defmodule OpsCenter.Runtime.QualityGate.Steps.Grep do
  @moduledoc """
  Shared grep machinery for allowlisted source-level checks.

  Scans source roots (default `lib/`) for a pattern and drops files the
  allowlist already tracks under `category`. Matching is by FILE, not by
  line — moving code inside an already-listed file does not trip the
  gate, while a violation in a new file does. Doc strings (heredocs) and
  whole-line comments are stripped before matching, so a mention inside
  documentation does not count as a use.

  Options:
    * `:roots` — repo-relative directories to scan (default `["lib"]`).
      Pass e.g. `["lib/my_app", "lib/my_app_web"]` to exclude mix tasks,
      where `IO.puts` in task output is legitimate.
  """

  alias OpsCenter.Runtime.QualityGate.Allowlist

  @doc """
  Scan `roots` under `root` for `pattern`, filtering through the
  allowlist entry for `category` in `config/quality_allowlist.txt`.

  Returns `:ok` or `{:error, hits}` where hits are
  `"path:line: content"` strings for files NOT covered by the allowlist.
  """
  @spec scan(Path.t(), Regex.t(), binary(), keyword()) :: :ok | {:error, [binary()]}
  def scan(root, pattern, category, opts \\ []) do
    allowed = allowlisted_files(category, root)
    roots = Keyword.get(opts, :roots, ["lib"])

    hits =
      roots
      |> Enum.flat_map(fn rel_root ->
        root
        |> Path.join(rel_root)
        |> Path.expand()
        |> Path.join("**/*.ex")
        |> Path.wildcard()
      end)
      |> Enum.reject(&String.ends_with?(&1, "_test.exs"))
      |> Enum.flat_map(fn file -> scan_file(file, root, pattern) end)

    unlisted =
      Enum.reject(hits, fn hit ->
        file = hit |> String.split(":") |> hd()
        file in allowed
      end)

    if unlisted == [], do: :ok, else: {:error, unlisted}
  end

  defp allowlisted_files(category, root) do
    root
    |> Path.join("config/quality_allowlist.txt")
    |> Allowlist.load_plain()
    |> Enum.filter(fn {cat, _file} -> cat == category end)
    |> Enum.map(fn {_cat, file} -> file end)
  end

  defp scan_file(file, root, pattern) do
    file
    |> File.read!()
    |> strip_docs_for_scan()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, n} ->
      if Regex.match?(pattern, line) do
        ["#{Path.relative_to(file, root)}:#{n}: #{String.trim(line)}"]
      else
        []
      end
    end)
  end

  @doc """
  Strip heredocs and whole-line comments from source, so a grep over
  code does not match a mention inside a doc string.
  """
  @spec strip_docs_for_scan(binary()) :: binary()
  def strip_docs_for_scan(source) do
    source
    |> remove_heredocs()
    |> String.split("\n")
    |> Enum.map_join("\n", fn line ->
      if line |> String.trim_leading() |> String.starts_with?("#"), do: "", else: line
    end)
  end

  defp remove_heredocs(source) do
    Regex.replace(~r/"{3}[\s\S]*?"{3}|'{3}[\s\S]*?'{3}/, source, fn block ->
      "\n" <>
        (block
         |> String.split("\n")
         |> Enum.drop(1)
         |> Enum.map_join("\n", fn _ -> "" end))
    end)
  end
end
