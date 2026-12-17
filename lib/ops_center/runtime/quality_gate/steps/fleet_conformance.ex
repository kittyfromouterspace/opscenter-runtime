defmodule OpsCenter.Runtime.QualityGate.Steps.FleetConformance do
  @moduledoc """
  Repo conventions as a gate step — opt-in.

  Written-down conventions drift the day they ship unless something checks
  them. This step reads the repo manifest (`.opscenter/repo.json`, schema
  in `docs/repo-manifest.md`). Without a manifest it **skips**: a repo
  adopts conformance by writing one.

  With a manifest it always checks (generic):

    * the manifest parses and carries the required keys;
    * every `docs.*` path exists;
    * the agent instructions file (`docs.agents`, default AGENTS.md)
      mentions the gate command (Codex and the agents.md standard read
      only AGENTS.md);
    * `.claude/settings.local.json` is not tracked (per-developer).

  It warns (passes) when the manifest has no `gate.fix_command`.

  Opinionated conventions run only when listed in the manifest's
  `"conventions"` array:

    * `"shared_docs"` — AGENTS.md cites `ops_center_runtime/docs/quality-gate.md`
      and `…/agent-workflow.md`;
    * `"no_git_hooks"` — no `.githooks/` directory (enforcement lives in
      the gate, not in hooks);
    * `"no_file_backlog"` — no tracked `BACKLOG.md` / `docs/backlog/**`
      beyond the prefixes frozen in `legacy_backlog` (the backlog lives in
      the tracker).

  An unknown convention name is an error, so a typo cannot silently turn
  a rule off. The step only reads files and `git ls-files`.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @manifest ".opscenter/repo.json"
  @schema 1
  @shared_docs ["ops_center_runtime/docs/quality-gate.md", "ops_center_runtime/docs/agent-workflow.md"]
  @conventions ["shared_docs", "no_git_hooks", "no_file_backlog"]

  @typedoc "One conformance finding."
  @type finding :: {:error | :warning, binary()}

  @impl true
  @spec run(keyword()) :: OpsCenter.Runtime.QualityGate.Step.result()
  def run(opts) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    if File.exists?(Path.join(cwd, @manifest)) do
      report(findings(cwd))
    else
      %{status: :skip, output: "SKIP: no #{@manifest} — repo conformance not adopted", error: nil}
    end
  end

  defp report([]) do
    %{status: :ok, output: "OK: #{@manifest} valid; conventions conform", error: nil}
  end

  defp report(findings) do
    status = if Enum.any?(findings, &match?({:error, _}, &1)), do: :error, else: :warning

    output =
      Enum.map_join(findings, "\n", fn
        {:error, msg} -> "✗ " <> msg
        {:warning, msg} -> "⚠ " <> msg
      end)

    %{
      status: status,
      output: "Repo conformance (see deps/ops_center_runtime/docs/repo-manifest.md):\n" <> output,
      error: if(status == :error, do: :nonconformant)
    }
  end

  @doc "All findings for the checkout at `cwd` (empty when it conforms)."
  @spec findings(Path.t()) :: [finding()]
  def findings(cwd) do
    tracked = tracked_files(cwd)

    case load_manifest(cwd) do
      {:ok, manifest} ->
        on = conventions(manifest)

        manifest_findings(manifest, cwd) ++
          conventions_findings(manifest) ++
          agents_findings(manifest, cwd, "shared_docs" in on) ++
          if("no_git_hooks" in on, do: hooks_findings(cwd), else: []) ++
          if("no_file_backlog" in on, do: backlog_findings(manifest, tracked), else: []) ++
          settings_findings(tracked)

      {:error, msg} ->
        [{:error, msg} | settings_findings(tracked)]
    end
  end

  defp conventions(manifest) do
    case manifest["conventions"] do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp conventions_findings(manifest) do
    case manifest["conventions"] do
      nil ->
        []

      list when is_list(list) ->
        for name <- list, name not in @conventions do
          {:error, "#{@manifest}: unknown convention #{inspect(name)} (known: #{Enum.join(@conventions, ", ")})"}
        end

      other ->
        [{:error, "#{@manifest}: \"conventions\" must be a list, got #{inspect(other)}"}]
    end
  end

  # --- manifest ---

  defp load_manifest(cwd) do
    path = Path.join(cwd, @manifest)

    with {:ok, body} <- read(path) do
      decode(body)
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} -> {:ok, body}
      {:error, :enoent} -> {:error, "#{@manifest} is missing"}
      {:error, reason} -> {:error, "#{@manifest} unreadable: #{inspect(reason)}"}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = manifest} -> {:ok, manifest}
      {:ok, _} -> {:error, "#{@manifest} must be a JSON object"}
      {:error, e} -> {:error, "#{@manifest} is not valid JSON: #{Exception.message(e)}"}
    end
  end

  defp manifest_findings(manifest, cwd) do
    schema =
      if manifest["schema"] == @schema,
        do: [],
        else: [{:error, "#{@manifest}: \"schema\" must be #{@schema}, got #{inspect(manifest["schema"])}"}]

    required =
      for key <- [["name"], ["gate", "command"], ["docs", "agents"]],
          not is_binary(get_in(manifest, key)) do
        {:error, "#{@manifest}: missing required string #{Enum.join(key, ".")}"}
      end

    docs =
      for {key, rel} <- Map.get(manifest, "docs") || %{},
          is_binary(rel),
          not File.exists?(Path.join(cwd, rel)) do
        {:error, "#{@manifest}: docs.#{key} points at #{rel}, which does not exist"}
      end

    fix =
      if is_binary(get_in(manifest, ["gate", "fix_command"])),
        do: [],
        else: [{:warning, "#{@manifest}: no gate.fix_command — adopt fix mode (docs/quality-gate.md)"}]

    schema ++ required ++ docs ++ fix
  end

  # --- AGENTS.md ---

  defp agents_findings(manifest, cwd, shared_docs?) do
    agents_rel = get_in(manifest, ["docs", "agents"]) || "AGENTS.md"

    case File.read(Path.join(cwd, agents_rel)) do
      {:ok, body} ->
        gate =
          case get_in(manifest, ["gate", "command"]) do
            cmd when is_binary(cmd) ->
              if String.contains?(body, cmd),
                do: [],
                else: [{:error, "#{agents_rel} does not mention the gate command `#{cmd}`"}]

            _ ->
              []
          end

        cites =
          for doc <- @shared_docs, shared_docs?, not String.contains?(body, doc) do
            {:error, "#{agents_rel} does not cite #{doc} (cite it as deps/#{doc})"}
          end

        gate ++ cites

      {:error, _} ->
        # A missing docs.agents file is already reported by manifest_findings.
        []
    end
  end

  # --- hooks, backlog, settings ---

  defp hooks_findings(cwd) do
    if File.dir?(Path.join(cwd, ".githooks")),
      do: [{:error, ".githooks/ exists — convention no_git_hooks: move checks into gate steps, repairs into fix"}],
      else: []
  end

  defp backlog_findings(manifest, tracked) do
    legacy = Map.get(manifest, "legacy_backlog") || []

    tracked
    |> Enum.filter(&backlog_file?/1)
    |> Enum.reject(fn path -> Enum.any?(legacy, &String.starts_with?(path, &1)) end)
    |> case do
      [] ->
        []

      files ->
        shown = files |> Enum.take(5) |> Enum.join(", ")
        more = if length(files) > 5, do: " (+#{length(files) - 5} more)", else: ""

        [
          {:error,
           "file backlog tracked: #{shown}#{more} — convention no_file_backlog: migrate to the tracker and delete " <>
             "(or freeze a legacy set via legacy_backlog in #{@manifest})"}
        ]
    end
  end

  defp backlog_file?(path) do
    Path.basename(path) == "BACKLOG.md" or String.starts_with?(path, "docs/backlog/")
  end

  defp settings_findings(tracked) do
    if ".claude/settings.local.json" in tracked,
      do: [
        {:error,
         ".claude/settings.local.json is tracked — it is per-developer; git rm --cached it, gitignore it, " <>
           "share curated settings in .claude/settings.json"}
      ],
      else: []
  end

  defp tracked_files(cwd) do
    case System.cmd("git", ["ls-files"], cd: cwd, stderr_to_stdout: true) do
      {out, 0} -> String.split(out, "\n", trim: true)
      _ -> []
    end
  end
end
