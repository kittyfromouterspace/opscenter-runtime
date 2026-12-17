defmodule OpsCenter.Runtime.QualityGate do
  @moduledoc """
  Shared quality gate runner — the codebase's fitness function.

  Owns the machinery every repo's gate needs: phased parallel execution,
  per-step logging with symlinks, toolchain assertion, and the allowlist
  ratchet. Each repo supplies its own steps via
  `OpsCenter.Runtime.QualityGate.Step` (or the canonical lists in
  `OpsCenter.Runtime.QualityGate.Best`).

  ## Architecture

  Steps are grouped into phases. Each phase runs after the previous:

    * **`:compile`** — the ONLY blocking phase. If it fails, subsequent
      phases do not run. A red build means every other step would fail
      or report noise.
    * **`:dev_checks`** — source-level lints (format, unused deps,
      unsafe atoms, debug output). Run in parallel.
    * **`:security`** — sobelow, deps.audit. Run in parallel.
    * **`:tests`** — mix test. Runs alone (needs the build).
    * **`:types`** — dialyzer. Runs alone (slow, memory-heavy).

  Within a phase, steps run concurrently up to `:max_concurrency`
  (default 4). Each step's output is captured and written to a log file.

  ## Per-step logging

  Every step writes a timestamped log to `log_dir` and updates a
  `latest-<step>.log` symlink. When a step is skipped, its symlink is
  removed so stale logs can't be mistaken for current results.

  The default `log_dir` is per checkout (`default_log_dir/1`):
  `<tmp>/quality-gate/<repo dir>-<hash of the absolute path>/`. Every
  fleet repo and every worktree of one repo gets its own directory, so two
  gates running side by side never overwrite each other's
  `latest-<step>.log` (B-2004). The result map carries the `:log_dir`
  used, and `print_report/1` prints it.

  ## Allowlist ratchet

  Steps can register violations against the allowlist. Known violations
  (in the file) are tolerated; new ones fail the gate. The allowlist is
  the same data structure the agent-side `Fitness` layer uses.

  ## Toolchain assertion

  Verifies `.tool-versions` matches the running Elixir/OTP before
  running anything, so a mismatch doesn't produce confusing step failures.

  ## Usage

      alias OpsCenter.Runtime.QualityGate.Best

      OpsCenter.Runtime.QualityGate.run(:my_app,
        phases: [
          compile: [OpsCenter.Runtime.QualityGate.Steps.Compile],
          dev_checks: Best.dev_checks(),
          security: Best.security([], phoenix: true),
          tests: [OpsCenter.Runtime.QualityGate.Steps.Test]
        ]
      )

  Usually wrapped by a repo's `scripts/quality.sh`. The first argument
  names the repo in logs and reports; it selects no built-in phases.
  """

  @default_max_concurrency 4

  @typedoc """
  A step in a phase. Either a bare module, or `{module, opts}` where opts
  can carry:
    * `:skip_if_failed` — a list of step names; if any of those steps
      FAILED earlier in the run, this step is skipped (not an error —
      e.g. the contract tests skip themselves when `test_setup` failed).
    * `:skip_if_missing` — a list of step names; if none of those steps
      RAN earlier (they were skipped), this step is skipped too.
    * any other keys — merged over the runner's base opts (`:cwd`,
      `:env`, `:log_dir`, `:allowlist_path`) and passed to `run/1`
      (e.g. `roots: [...]` for the grep-ratchet steps, B-4751).
  """
  @type step :: module() | {module(), keyword()}

  @typedoc "Phase configuration: a list of steps."
  @type phase :: [step()]

  @doc """
  Run the quality gate for a repo.

  Options:
    * `:cwd` — project root (default: `File.cwd!()`)
    * `:env` — `:dev` | `:test` | `:prod` (default: `:test`)
    * `:log_dir` — per-step log output (default: `default_log_dir/1` of
      `:cwd`)
    * `:max_concurrency` — parallel step cap per phase (default: 4; pass a
      number ≥ the phase length to run a whole phase unbounded)
    * `:phases` — keyword list of phase name → [steps]
    * `:allowlist_path` — override the allowlist file path
    * `:steps` — a flat list of steps to run with no phase separation
      (the standalone single-step path)
    * `:auditor` — the Discharge Nurse module (default: off; opt in per
      repo, e.g. `auditor: OpsCenter.Runtime.QualityGate.Auditor`). After the
      phases it audits the run itself — a planned step that produced no
      row, a red row inside a green verdict, a failure with no output,
      and (for steps declaring `audit: :strict`) a success with no
      evidence. Any `:error` finding fails the gate.

  Returns `%{status: :ok | :failed, results: %{step_name => result()},
  log_dir: Path.t(), cache: map()}` (`cache` is `cache_state/3` from before
  the first step) where each result is `%{status: :ok | :error | :skip | :warning,
  output: binary()}`. A `:warning` is reported but does not fail the
  gate — it means "passed, but look at this".
  """
  @spec run(atom(), keyword()) :: %{status: atom(), results: map(), log_dir: Path.t(), cache: map()}
  def run(repo, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    env = Keyword.get(opts, :env, :test)
    log_dir = Keyword.get_lazy(opts, :log_dir, fn -> default_log_dir(cwd) end)
    max_concurrency = Keyword.get(opts, :max_concurrency, @default_max_concurrency)
    allowlist_path = Keyword.get(opts, :allowlist_path, "config/quality_allowlist.txt")

    phases =
      case Keyword.get(opts, :steps) do
        nil -> Keyword.get(opts, :phases, default_phases(repo))
        steps -> [steps: steps]
      end

    File.mkdir_p!(log_dir)
    # Snapshot before any step runs: afterwards every cache exists.
    cache = cache_state(cwd, env, phases)

    with :ok <- assert_toolchain(cwd),
         {:ok, results, status} <-
           run_phases(phases, cwd, env, log_dir, max_concurrency, allowlist_path) do
      {results, status} = audit_run(phases, results, status, log_dir, opts)

      %{status: status, results: results, log_dir: log_dir, cache: cache}
    else
      {:error, _reason} ->
        %{status: :failed, results: %{}, log_dir: log_dir, cache: cache}
    end
  end

  @doc """
  Which build caches a gate run starts with (B-2321). A run that has to
  build them is much slower than one that reuses them, so whoever sizes a
  gate deadline from past runs needs to tell the two apart.

    * `"build"` — `"hit"` when `_build/<env>/lib` already has compiled
      apps, else `"cold"`.
    * `"plt"` — `"hit"` when a dialyzer PLT already exists (dialyxir's
      `priv/plts/` or `_build/*/dialyxir_*.plt`, or `$DIALYZER_PLT_DIR`),
      `"built"` when none exists and a dialyzer step is planned, else
      `"n/a"`.
  """
  @spec cache_state(Path.t(), atom(), keyword()) :: %{binary() => binary()}
  def cache_state(cwd, env, phases) do
    build =
      case File.ls(Path.join([cwd, "_build", to_string(env), "lib"])) do
        {:ok, [_ | _]} -> "hit"
        _ -> "cold"
      end

    plt =
      cond do
        plt_present?(cwd) -> "hit"
        dialyzer_planned?(phases) -> "built"
        true -> "n/a"
      end

    %{"build" => build, "plt" => plt}
  end

  defp plt_present?(cwd) do
    plt_dir = System.get_env("DIALYZER_PLT_DIR")

    [
      Path.join([cwd, "priv", "plts", "*.plt"]),
      Path.join([cwd, "_build", "*", "dialyxir_*.plt"]),
      plt_dir && Path.join(plt_dir, "*.plt")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.any?(&(Path.wildcard(&1) != []))
  end

  defp dialyzer_planned?(phases) do
    phases
    |> Enum.flat_map(fn {_phase, steps} -> steps end)
    |> Enum.any?(&(step_name(&1) =~ "dialyzer"))
  end

  @doc """
  The default per-step log directory for a checkout:
  `<tmp>/quality-gate/<basename of cwd>-<8 hex chars of the absolute path>`.

  Stable across runs of the same checkout, disjoint between checkouts —
  so repos and worktrees never share `latest-<step>.log` symlinks.
  `<tmp>` is `System.tmp_dir!/0` (honours `$TMPDIR`).
  """
  @spec default_log_dir(Path.t()) :: Path.t()
  def default_log_dir(cwd) do
    abs = Path.expand(cwd)

    hash =
      abs
      |> :erlang.phash2(0x100000000)
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(8, "0")

    Path.join([System.tmp_dir!(), "quality-gate", "#{Path.basename(abs)}-#{hash}"])
  end

  @doc """
  Run a repo's fixable steps in fix mode: repair what can be repaired
  mechanically (formatting, derived-artifact rebuilds), then report what
  changed.

  Steps are modules implementing the optional `fix/1` callback (see
  `OpsCenter.Runtime.QualityGate.Step`); modules without it are skipped with a
  note. Fixes run **sequentially**, never in a parallel phase — they mutate
  the working tree, and two concurrent rewriters are a race. Each fix gets
  the same per-step log + `latest-<step>.log` symlink as a gate run.

  Options:
    * `:cwd` — project root (default: `File.cwd!()`)
    * `:env` — default `:dev` (fixes target the dev tree, not the test build)
    * `:log_dir` — per-step log output (default: `default_log_dir/1` of
      `:cwd`)
    * `:steps` — the repo's fixable steps (required; repos pass their own
      `fixable_steps/0`)

  Returns `%{status: :ok | :failed, results: map(), changed: [binary()],
  log_dir: Path.t()}`.
  `changed` is the list of working-tree paths that became dirty while the
  fixes ran (`git status --porcelain` before/after) — the caller prints it
  with a "commit this, then re-run the gate" hint. It is a hint, not proof:
  a file already dirty before the run does not show up again.
  """
  @spec fix(atom(), keyword()) :: %{
          status: atom(),
          results: map(),
          changed: [binary()],
          log_dir: Path.t()
        }
  def fix(_repo, opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())
    env = Keyword.get(opts, :env, :dev)
    log_dir = Keyword.get_lazy(opts, :log_dir, fn -> default_log_dir(cwd) end)
    steps = Keyword.get(opts, :steps, [])

    File.mkdir_p!(log_dir)

    case assert_toolchain(cwd) do
      :ok ->
        before = porcelain(cwd)

        step_opts = [cwd: cwd, env: env, log_dir: log_dir]

        results =
          Map.new(steps, fn step ->
            mod = step_mod(step)
            name = step_name(step)

            # ensure_loaded first: function_exported?/3 returns false for
            # modules nobody has loaded yet (e.g. under mix run --no-start),
            # which would skip every fix.
            result =
              if Code.ensure_loaded?(mod) and function_exported?(mod, :fix, 1) do
                try do
                  mod.fix(step_opts)
                rescue
                  e ->
                    %{status: :error, output: "fix crashed: #{Exception.format(:error, e)}", error: :crashed}
                catch
                  kind, reason ->
                    %{status: :error, output: "fix crashed (#{kind}): #{inspect(reason)}", error: :crashed}
                end
              else
                %{
                  status: :skip,
                  output: "#{inspect(mod)} has no fix/1 — nothing it can repair automatically"
                }
              end

            write_step_log(log_dir, name, result)
            {name, result}
          end)

        changed = porcelain(cwd) -- before

        %{
          status: if(has_errors?(results), do: :failed, else: :ok),
          results: results,
          changed: changed,
          log_dir: log_dir
        }

      {:error, _reason} ->
        %{status: :failed, results: %{}, changed: [], log_dir: log_dir}
    end
  end

  # `git status --porcelain` lines (status + path), sorted, for the
  # before/after diff in fix mode. Not a git repo / no git → no diff.
  defp porcelain(cwd) do
    case System.cmd("git", ["status", "--porcelain"], cd: cwd, stderr_to_stdout: false) do
      {out, 0} -> out |> String.split("\n", trim: true) |> Enum.sort()
      _ -> []
    end
  end

  @doc """
  Print a per-step report of a `run/2` or `fix/2` result to stdout.

  One mark per step (`✓` ok, `⚠` warning, `✗` error, `↷` skipped), and
  for non-ok steps their full output, indented — a warning's text (e.g.
  "graph older than the code, run fix") must reach the terminal, not just
  the log file. Ends with the overall verdict. For a fix result, also
  lists the `changed` working-tree paths; when the result carries
  `:log_dir`, prints where the per-step logs are.

  The `scripts/quality.sh` wrappers call this before halting with the
  status as exit code.
  """
  @spec print_report(map()) :: :ok
  def print_report(%{results: results} = run) do
    results
    |> Enum.sort()
    |> Enum.each(fn {name, result} ->
      IO.puts("#{status_mark(result.status)} #{name}")

      if result.status in [:error, :warning] do
        result.output
        |> String.trim_trailing()
        |> String.split("\n")
        |> Enum.each(&IO.puts("    " <> &1))
      end
    end)

    case run do
      %{changed: [_ | _] = changed} ->
        IO.puts("\nchanged: " <> Enum.join(changed, ", "))

      _ ->
        :ok
    end

    case run do
      %{log_dir: log_dir} when is_binary(log_dir) -> IO.puts("logs: #{log_dir}/latest-<step>.log")
      _ -> :ok
    end

    IO.puts("== #{run.status |> to_string() |> String.upcase()} ==")
    :ok
  end

  defp status_mark(:ok), do: "✓"
  defp status_mark(:warning), do: "⚠"
  defp status_mark(:error), do: "✗"
  defp status_mark(:skip), do: "↷"

  # The Discharge Nurse: after the phases, audit the run itself. The audit
  # row lands in the results (with its own log + symlink like any other
  # step), and any :error finding fails the gate.
  defp audit_run(phases, results, status, log_dir, opts) do
    case Keyword.get(opts, :auditor, false) do
      false ->
        {results, status}

      nil ->
        {results, status}

      auditor ->
        planned = Enum.flat_map(phases, fn {_phase, steps} -> steps end)
        findings = auditor.audit(planned, results, reported_status: status)
        name = auditor.row_name()

        output =
          Enum.map_join(findings, "\n", fn f ->
            "#{severity_mark(f.severity)} #{f.kind} [#{f.step}] — #{f.detail}"
          end)

        result =
          if findings == [] do
            %{status: :ok, output: "OK: gate run audited — #{map_size(results)} steps, no findings"}
          else
            %{
              status: if(Enum.any?(findings, &(&1.severity == :error)), do: :error, else: :warning),
              output: "Gate audit findings:\n" <> output
            }
          end

        write_step_log(log_dir, name, result)
        # The audit MERGES with the phases' verdict — a red row stays red
        # even when the audit itself only has warnings.
        audit_status = normalize(result.status)
        final_status = if status == :failed or audit_status == :failed, do: :failed, else: :ok
        {Map.put(results, name, result), final_status}
    end
  end

  # An :ok audit keeps the gate's status; a :warning audit is reported but
  # does not sink an otherwise green gate.
  defp normalize(:ok), do: :ok
  defp normalize(:warning), do: :ok
  defp normalize(:error), do: :failed

  defp severity_mark(:error), do: "✗"
  defp severity_mark(:warning), do: "⚠"

  @doc """
  Check the toolchain: `.tool-versions` must match the running Elixir/OTP.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec assert_toolchain(Path.t()) :: :ok | {:error, term()}
  def assert_toolchain(cwd) do
    tool_versions = Path.join(cwd, ".tool-versions")

    if File.exists?(tool_versions) do
      required = parse_tool_versions(tool_versions)
      actual = actual_toolchain()

      case mismatches(required, actual) do
        [] -> :ok
        mismatches -> {:error, {:toolchain_mismatch, mismatches}}
      end
    else
      :ok
    end
  end

  # --- phase execution ---

  defp run_phases(phases, cwd, env, log_dir, max_concurrency, allowlist_path) do
    # Steps declaring `skip_if_failed: [...]` are held back until we know
    # whether any of those steps failed — so the walk needs the full phase
    # list in hand, which it has. `failed_names` accumulates across phases.
    {results, compile_failed?, remaining, _final_failed} =
      Enum.reduce_while(
        phases,
        {%{}, false, [], MapSet.new()},
        fn {phase, steps}, {results, compile_failed?, remaining, failed_names_acc} ->
          if compile_failed? do
            {:halt, {results, compile_failed?, steps ++ remaining, failed_names_acc}}
          else
            {runnable, skipped} =
              Enum.split_with(steps, fn step ->
                not skip_step?(step, failed_names_acc, results)
              end)

            # Clear this phase's symlinks BEFORE running: each step that
            # runs recreates its own; a skipped phase leaves nothing behind.
            Enum.each(steps, &remove_stale_symlink(log_dir, step_name(&1)))

            # Skipped steps still get a result row (status :skip) so the
            # report shows why they did not run.
            skip_results =
              Map.new(skipped, fn step ->
                {step_name(step), %{status: :skip, output: "skipped: dependency failed earlier in the gate"}}
              end)

            {phase_results, _} =
              run_phase(runnable, cwd, env, log_dir, max_concurrency, allowlist_path)

            new_results = Map.merge(results, Map.merge(phase_results, skip_results))
            new_failed = MapSet.union(failed_names_acc, failed_step_names(phase_results))
            new_compile_failed? = phase == :compile and phase_errored?(phase_results)

            if new_compile_failed? do
              {:cont, {new_results, true, remaining, new_failed}}
            else
              {:cont, {new_results, false, remaining, new_failed}}
            end
          end
        end
      )

    # Phases that never ran because compile halted the walk: record them as
    # skipped (with a reason) and clear their stale symlinks.
    unrun =
      if compile_failed? do
        ran = count_run_phases(phases, results)
        phases |> Enum.drop(ran) |> Enum.flat_map(fn {_p, steps} -> steps end)
      else
        remaining
      end

    unrun_results =
      Map.new(unrun, fn step ->
        {step_name(step), %{status: :skip, output: "skipped: compile failed (the only blocking step)"}}
      end)

    Enum.each(unrun, &remove_stale_symlink(log_dir, step_name(&1)))

    final_results = Map.merge(results, unrun_results)

    if compile_failed? do
      {:ok, final_results, :failed}
    else
      status = if has_errors?(final_results), do: :failed, else: :ok
      {:ok, final_results, status}
    end
  end

  # Names of steps in a phase that ERRORED (warnings don't count).
  defp failed_step_names(phase_results) do
    phase_results
    |> Enum.filter(fn {_name, result} -> result.status == :error end)
    |> MapSet.new(fn {name, _result} -> name end)
  end

  # A step is skipped when a step it depends on FAILED. Dependencies can
  # name a step by its log key (e.g. "test_setup").
  defp skip_step?(step, failed_names, _results) do
    opts = step_opts(step)
    deps = Keyword.get(opts, :skip_if_failed, [])
    Enum.any?(deps, &MapSet.member?(failed_names, &1))
  end

  # How many phases produced a result row (used to derive the unrun tail).
  defp count_run_phases(phases, results) do
    phases
    |> Enum.map(fn {_phase, steps} -> Enum.map(steps, &step_name/1) end)
    |> Enum.find_index(fn names -> not Enum.all?(names, &Map.has_key?(results, &1)) end)
    |> case do
      nil -> length(phases)
      idx -> idx
    end
  end

  defp step_opts({_mod, opts}) when is_list(opts), do: opts
  defp step_opts(mod) when is_atom(mod), do: []

  # The bare module for a step config.
  defp step_mod({mod, _opts}) when is_atom(mod), do: mod
  defp step_mod(mod) when is_atom(mod), do: mod

  # Did this phase's steps include an ERROR? (warnings do not count)
  defp phase_errored?(phase_results), do: has_errors?(phase_results)

  # Run a single phase: steps in parallel, per-step logging + symlinks.
  defp run_phase(steps, cwd, env, log_dir, max_concurrency, allowlist_path) do
    step_opts = [
      cwd: cwd,
      env: env,
      log_dir: log_dir,
      allowlist_path: allowlist_path
    ]

    results =
      steps
      |> Task.async_stream(
        fn step ->
          mod = step_mod(step)
          name = step_name(step)

          # Per-step tuple opts merge over the base opts (B-4751): custom
          # keys like :roots reach the step; skip keys are ignored by
          # steps that don't read them.
          run_opts = Keyword.merge(step_opts, step_opts(step))

          {micros, result} =
            :timer.tc(fn ->
              try do
                mod.run(run_opts)
              rescue
                e -> %{status: :error, output: "step crashed: #{Exception.format(:error, e)}", error: :crashed}
              catch
                kind, reason ->
                  %{status: :error, output: "step crashed (#{kind}): #{inspect(reason)}", error: :crashed}
              end
            end)

          # Wall time per step, for the machine-readable report (B-2006).
          result = Map.put(result, :duration_ms, div(micros, 1000))

          write_step_log(log_dir, name, result)
          {name, result}
        end,
        max_concurrency: max_concurrency,
        ordered: true,
        # No timeout: `mix format` over 1000+ files, `mix test`, and
        # dialyzer's PLT build all legitimately run for minutes. The
        # default 5s killed them mid-step (B-1944).
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {name, result}} -> [{name, result}]
        {:exit, _reason} -> []
      end)
      |> Map.new()

    {results, results}
  end

  # --- logging ---

  # Remove a step's symlink — called for every step in a phase BEFORE it
  # runs, so a step that fails to start (skipped after a red compile) can't
  # leave the previous run's symlink behind masquerading as current output.
  defp remove_stale_symlink(log_dir, name) do
    symlink = Path.join(log_dir, "latest-#{name}.log")
    if File.exists?(symlink), do: File.rm(symlink)
    :ok
  end

  defp write_step_log(log_dir, step_name, result) do
    timestamp = DateTime.to_iso8601(DateTime.utc_now())
    log_file = Path.join(log_dir, "#{step_name}-#{timestamp}.log")

    File.write(log_file, result.output)

    # Symlink: latest-<step>.log → this run's log
    symlink = Path.join(log_dir, "latest-#{step_name}.log")
    File.rm(symlink)
    File.ln_s(log_file, symlink)

    :ok
  end

  # --- toolchain helpers ---

  defp parse_tool_versions(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&String.split(&1, ~r/\s+/, trim: true))
    |> Enum.filter(fn parts -> length(parts) >= 2 end)
    |> Enum.map(fn [name, version | _] -> {name, version} end)
  end

  @doc "The actual running toolchain (erlang, elixir versions)."
  @spec actual_toolchain() :: [{binary(), binary()}]
  def actual_toolchain do
    erl_version = :otp_release |> :erlang.system_info() |> List.to_string()

    elixir_version =
      case :application.get_key(:elixir, :vsn) do
        {:ok, vsn} -> List.to_string(vsn)
        :undefined -> "unknown"
      end

    [{"erlang", erl_version}, {"elixir", elixir_version}]
  end

  # Version comparison is the same the bash gates use:
  #   * elixir — the pin may carry an "-otp-NN" suffix ("1.19.6-otp-28");
  #     strip it and compare exactly ("1.19.6")
  #   * erlang — compare the MAJOR only: a pin of "28.5.0.7" should run on
  #     any OTP 28, the same way asdf's "erlang 28" acts
  #   * anything else (nodejs, ...) is not checked
  # A name with no pin, or no actual, is not a mismatch.
  defp mismatches(required, actual) do
    required
    |> Enum.filter(fn {name, _version} -> name in ~w(elixir erlang) end)
    |> Enum.reject(fn {name, version} ->
      case List.keyfind(actual, name, 0) do
        {^name, actual_version} -> version_matches?(name, version, actual_version)
        nil -> true
      end
    end)
  end

  defp version_matches?("elixir", required, actual) do
    required |> String.split("-otp-") |> hd() |> String.trim() == actual
  end

  defp version_matches?("erlang", required, actual) do
    required |> String.split(".") |> hd() == actual
  end

  defp version_matches?(_name, required, actual), do: required == actual

  # --- defaults ---

  @doc """
  The phase skeleton used when `run/2` gets neither `:phases` nor `:steps`:
  every phase present and empty. Pass `:phases` to configure a repo.
  """
  @spec default_phases(atom()) :: keyword()
  def default_phases(_repo) do
    [
      compile: [],
      dev_checks: [],
      security: [],
      tests: [],
      types: []
    ]
  end

  # --- helpers ---

  defp has_errors?(results) do
    Enum.any?(results, fn {_name, result} -> result.status == :error end)
  end

  defp step_name(step) do
    step
    |> step_mod()
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end
end
