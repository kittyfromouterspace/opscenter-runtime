defmodule OpsCenter.Runtime.QualityGate.Steps.Confidentiality do
  @moduledoc """
  Quality gate step: nothing deployment-specific in the tracked tree.

  gitleaks finds credentials; this step finds what is not a credential but
  still must not be published: an organisation's own names, hosts and
  topology, agent session notes, local databases, personal paths.

  Scans the tracked files (`git ls-files`, as on disk now) with:

  **Built-in rules** (public, safe to ship):
    * tracked agent/session directories: `.opencode/`, `.claude/`, `.serena/`
    * local database files: `*.db`, `*.sqlite`, `*.sqlite3`
    * home-directory paths `/home/<name>/` (generic container users such as
      `app`, `runner`, `ubuntu`, `node`, `user` are fine)
    * public IPv4 literals — anything that is not private, loopback,
      link-local, documentation (192.0.2/24, 198.51.100/24, 203.0.113/24),
      unspecified/broadcast/multicast, a well-known public resolver, or part
      of a longer dotted version string

  **Operator denylist** (private — never committed): one regex per line
  (case-insensitive, `#` comments), read from the file named by
  `OPS_CENTER_DENYLIST_FILE` or from the content of `OPS_CENTER_DENYLIST`
  (a CI secret). Matched against file contents and paths. Hits are reported
  as `path:line: denylist pattern #N` — the matched text is never echoed,
  because CI logs of a public repository are public too.

  Without a denylist the step warns locally and FAILS when `CI` is set.

  **Allowlist** (`config/confidentiality_allowlist.txt`, committed) for
  intentional exceptions:

      # comment
      ip 104.16.0.0/13          # an IP or CIDR the code really needs
      path test/fixtures/**     # skip these files for all rules
      home builder              # a generic /home/<name> used in images

  Binary files (containing a NUL byte) are skipped.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  import Bitwise

  alias OpsCenter.Runtime.QualityGate.Steps.SecretScan

  @allowlist_file "config/confidentiality_allowlist.txt"
  @session_dirs [".opencode/", ".claude/", ".serena/"]
  @db_exts [".db", ".sqlite", ".sqlite3"]
  @generic_homes ~w(app user runner ubuntu node build builder deploy www-data nobody USER)
  @public_resolvers ~w(1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112)
  @ipv4 ~r/(?<![\w.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\w.]*\d)(?!\.\d)/
  @home ~r{/home/([A-Za-z_][A-Za-z0-9_.-]*)/}

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    with {:ok, files} <- SecretScan.tracked_files(root),
         {:ok, denylist} <- load_denylist() do
      allow = load_allowlist(root)
      files = Enum.reject(files, &path_allowed?(&1, allow))

      hits =
        Enum.flat_map(files, fn rel ->
          path_hits(rel, denylist) ++ content_hits(root, rel, denylist, allow)
        end)

      summarize(hits, length(files), denylist)
    end
  end

  # --- denylist -------------------------------------------------------------

  defp load_denylist do
    raw =
      case {System.get_env("OPS_CENTER_DENYLIST_FILE"), System.get_env("OPS_CENTER_DENYLIST")} do
        {path, _} when is_binary(path) and path != "" ->
          case File.read(path) do
            {:ok, content} -> {:ok, content}
            {:error, reason} -> {:error, "cannot read OPS_CENTER_DENYLIST_FILE (#{inspect(reason)})"}
          end

        {_, content} when is_binary(content) and content != "" ->
          {:ok, content}

        _ ->
          {:ok, nil}
      end

    case raw do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, content} ->
        compile_denylist(content)

      {:error, msg} ->
        error("FAIL: #{msg}")
    end
  end

  defp compile_denylist(content) do
    content
    |> String.split(~r/\R/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {pattern, n}, {:ok, acc} ->
      case Regex.compile(pattern, "i") do
        {:ok, re} -> {:cont, {:ok, [{n, re} | acc]}}
        {:error, _} -> {:halt, error("FAIL: invalid denylist pattern #{"#"}#{n}")}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      other -> other
    end
  end

  # --- allowlist ------------------------------------------------------------

  defp load_allowlist(root) do
    path = Path.join(root, @allowlist_file)

    lines =
      case File.read(path) do
        {:ok, content} -> String.split(content, ~r/\R/)
        _ -> []
      end

    Enum.reduce(lines, %{ips: [], paths: [], homes: []}, fn line, acc ->
      line = line |> String.split("#", parts: 2) |> hd() |> String.trim()

      case String.split(line, ~r/\s+/, parts: 2) do
        ["ip", v] -> Map.update!(acc, :ips, &[parse_cidr(v) | &1])
        ["path", v] -> Map.update!(acc, :paths, &[glob_regex(v) | &1])
        ["home", v] -> Map.update!(acc, :homes, &[v | &1])
        _ -> acc
      end
    end)
  end

  defp parse_cidr(v) do
    {addr, bits} =
      case String.split(v, "/") do
        [a, b] -> {a, String.to_integer(b)}
        [a] -> {a, 32}
      end

    case :inet.parse_ipv4_address(String.to_charlist(addr)) do
      {:ok, ip} -> {ip_int(ip), bits}
      _ -> nil
    end
  end

  defp glob_regex(glob) do
    glob
    |> Regex.escape()
    |> String.replace("\\*\\*", ".*")
    |> String.replace("\\*", "[^/]*")
    |> then(&Regex.compile!("^" <> &1 <> "$"))
  end

  defp path_allowed?(rel, allow), do: Enum.any?(allow.paths, &Regex.match?(&1, rel))

  # --- rules ----------------------------------------------------------------

  defp path_hits(rel, denylist) do
    session =
      if Enum.any?(@session_dirs, &String.starts_with?(rel, &1)),
        do: ["#{rel}: tracked agent/session file"],
        else: []

    db =
      if Enum.any?(@db_exts, &String.ends_with?(rel, &1)),
        do: ["#{rel}: tracked local database file"],
        else: []

    deny =
      for {n, re} <- denylist || [], Regex.match?(re, rel) do
        "#{rel}: path matches denylist pattern ##{n}"
      end

    session ++ db ++ deny
  end

  defp content_hits(root, rel, denylist, allow) do
    case File.read(Path.join(root, rel)) do
      {:ok, content} ->
        if String.contains?(content, <<0>>) do
          []
        else
          content
          |> String.split("\n")
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {line, n} -> line_hits(line, "#{rel}:#{n}", denylist, allow) end)
        end

      _ ->
        []
    end
  end

  defp line_hits(line, where, denylist, allow) do
    home =
      if Enum.any?(Regex.scan(@home, line, capture: :all_but_first), fn [name] ->
           name not in @generic_homes and name not in allow.homes
         end),
         do: ["#{where}: home-directory path"],
         else: []

    ip =
      if Enum.any?(Regex.scan(@ipv4, line), &public_ip?(&1, allow)),
        do: ["#{where}: public IPv4 literal"],
        else: []

    deny =
      for {n, re} <- denylist || [], Regex.match?(re, line) do
        "#{where}: denylist pattern ##{n}"
      end

    home ++ ip ++ deny
  end

  defp public_ip?([literal | octets], allow) do
    nums = Enum.map(octets, &String.to_integer/1)

    cond do
      Enum.any?(nums, &(&1 > 255)) -> false
      literal in @public_resolvers -> false
      not global?(List.to_tuple(nums)) -> false
      allowlisted_ip?(ip_int(List.to_tuple(nums)), allow) -> false
      true -> true
    end
  end

  defp global?({a, b, c, _}) do
    not (a == 0 or a == 10 or a == 127 or a >= 224 or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168) or
           (a == 100 and b in 64..127) or
           (a == 192 and b == 0 and c == 2) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113) or
           (a == 198 and b in 18..19))
  end

  defp allowlisted_ip?(int, allow) do
    Enum.any?(allow.ips, fn
      {net, bits} ->
        mask = bnot((1 <<< (32 - bits)) - 1) &&& 0xFFFFFFFF
        (int &&& mask) == (net &&& mask)

      nil ->
        false
    end)
  end

  defp ip_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  # --- result ---------------------------------------------------------------

  defp summarize([], count, nil) do
    if ci?() do
      error(
        "FAIL: no denylist configured in CI — set OPS_CENTER_DENYLIST (secret) or OPS_CENTER_DENYLIST_FILE.\n" <>
          "#{count} tracked files passed the built-in rules"
      )
    else
      %{
        status: :warning,
        output:
          "WARNING: no denylist configured (OPS_CENTER_DENYLIST_FILE / OPS_CENTER_DENYLIST); " <>
            "only built-in rules ran. #{count} tracked files clean.",
        error: nil
      }
    end
  end

  defp summarize([], count, denylist) do
    %{
      status: :ok,
      output: "#{count} tracked files clean (built-in rules + #{length(denylist)} denylist patterns)",
      error: nil
    }
  end

  defp summarize(hits, count, _denylist) do
    error(
      "FAIL: #{length(hits)} confidentiality finding(s) in #{count} tracked files:\n" <>
        Enum.join(hits, "\n") <>
        "\n\nRemove the content, or add an intentional exception to #{@allowlist_file}."
    )
  end

  defp error(output), do: %{status: :error, output: output, error: :confidentiality}

  defp ci?, do: System.get_env("CI") not in [nil, "", "0", "false"]
end
