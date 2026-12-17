defmodule OpsCenter.Runtime.QualityGate.Shell do
  @moduledoc """
  Runs a command as a quality-gate step, capturing combined output and
  mapping the exit code to a `Step.result()`.

  Repo steps are thin wrappers over this: they name the command and its
  arguments (each repo's steps know their own `MIX_ENV`, flags, and
  env-var escape hatches) and this module handles the mechanics —
  working directory, env, `nice`, and the exit-code mapping.

  ## Options

    * `:cd` — working directory (default: the caller's cwd)
    * `:env` — extra environment variables (default: `%{}`)
    * `:nice` — run under `nice -n N` (for the CPU-heavy analysers that
      share a phase with the latency-sensitive test suite)
    * `:warn_exit` — an exit code that means "passed with warnings"
      (mapped to `status: :warning`, which does not fail the gate)
    * `:skip_if_unavailable` — when the binary does not exist, return
      `status: :skip` instead of `status: :error` (e.g. a tool that is
      only installed for the release flow)

  ## Examples

      Shell.run("mix", ["compile", "--warnings-as-errors"], cd: cwd, env: %{"MIX_ENV" => "test"})
      Shell.run("cargo", ["test", "--release"], cd: "native/my_nif")
      Shell.run("mix", ["sobelow", "--exit"], nice: 15, cd: cwd, env: %{"MIX_ENV" => "dev"})
  """

  alias OpsCenter.Runtime.QualityGate.Step

  @doc """
  Run `cmd` with `args` and return a `Step.result()`.

  Output is combined stdout+stderr so a step's log has everything the
  developer needs to diagnose the failure.
  """
  @spec run(binary(), [binary()], keyword()) :: Step.result()
  def run(cmd, args, opts \\ []) do
    cond do
      skip_if_unavailable?(cmd, opts) ->
        %{status: :skip, output: "#{cmd} not available — skipped", error: nil}

      not available?(cmd, opts) ->
        %{
          status: :error,
          output: "#{cmd} not found on PATH — install it, or configure this step as skip_if_unavailable",
          error: :not_found
        }

      true ->
        {cmd, args} = with_nice(cmd, args, opts)
        env = Keyword.get(opts, :env, %{})
        cd = Keyword.get(opts, :cd)

        # System.cmd does NOT resolve a relative executable against :cd.
        # Only commands that CARRY a path (a repo's own ./scripts/xxx) need
        # expanding — a bare name like "mix" must stay on PATH.
        cmd =
          if cd != nil and String.contains?(cmd, "/"),
            do: Path.expand(cmd, cd),
            else: cmd

        result =
          if cd do
            System.cmd(cmd, args, cd: cd, env: env, stderr_to_stdout: true)
          else
            System.cmd(cmd, args, env: env, stderr_to_stdout: true)
          end

        from_exit(result, opts)
    end
  end

  @doc "Map an exit code to a step status (`:ok`, `:warning`, `:error`)."
  @spec from_exit({Collectable.t(), non_neg_integer()}, keyword()) :: Step.result()
  def from_exit({output, code}, opts \\ []) do
    %{status: status(code, opts), output: to_string(output), error: error(code, opts)}
  end

  defp status(0, _opts), do: :ok

  defp status(code, opts) do
    case Keyword.get(opts, :warn_exit) do
      ^code when is_integer(code) -> :warning
      _ -> :error
    end
  end

  defp error(0, _opts), do: nil

  defp error(code, opts) do
    if Keyword.get(opts, :warn_exit) == code, do: nil, else: {:exit, code}
  end

  defp skip_if_unavailable?(cmd, opts) do
    Keyword.get(opts, :skip_if_unavailable, false) and not available?(cmd, opts)
  end

  # `nice` is a shell builtin on some platforms and a binary on others; the
  # binary form works for both, and a missing `nice` degrades to running the
  # command unwrapped rather than failing the step.
  defp with_nice(cmd, args, opts) do
    case Keyword.get(opts, :nice) do
      nil -> {cmd, args}
      level -> {"nice", ["-n", Integer.to_string(level), cmd | args]}
    end
  end

  defp available?(cmd, opts) do
    # A command with a path separator is resolved against :cd (or the
    # current directory) — a repo's own scripts/xxx is not on PATH.
    if String.contains?(cmd, "/") do
      base = Keyword.get(opts, :cd) || File.cwd!()
      File.exists?(Path.expand(cmd, base))
    else
      case :os.find_executable(String.to_charlist(cmd)) do
        false -> false
        _path -> true
      end
    end
  end
end
