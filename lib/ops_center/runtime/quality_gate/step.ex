defmodule OpsCenter.Runtime.QualityGate.Step do
  @moduledoc """
  Behaviour for a quality gate step.

  A step is a single verification (compile, format, sobelow, dialyzer, ...).
  Each repo implements its own steps; the shared runner executes them in
  phases with bounded concurrency and per-step logging.

  ## Contract

      @impl true
      def run(opts) do
        case MyStep.verify(opts) do
          :ok -> %{status: :ok, output: "..."}
          {:error, reason} -> %{status: :error, output: "...", error: reason}
        end
      end

  The step name (used for logging, symlinks, and allowlist keys) is derived
  from the module name: `MyApp.Steps.Compile` → `"compile"`.

  ## opts

  A keyword list the runner passes through:
    * `:cwd` — the project root (where mix.exs lives)
    * `:env` — `:dev` | `:test` | `:prod`
    * `:log_dir` — where per-step logs are written
    * `:allowlist` — the allowlist module (or nil)
  """

  @typedoc "The result of running a step."
  @type result :: %{
          status: :ok | :error | :skip | :warning,
          output: binary(),
          error: term() | nil
        }

  @doc """
  Run the step. Returns a `result` map.

  Steps must be deterministic and side-effect-free (beyond their own
  logging). The runner handles concurrency, logging, and allowlist checks.
  """
  @callback run(opts :: keyword()) :: result()

  @doc """
  Repair what the step checks, when that is safe and mechanical: apply
  formatting, rebuild a derived artifact, reseed a generated file. Returns
  a `result` map whose output says what was repaired (list the files).

  Unlike `run/1`, `fix/1` MAY mutate the working tree — that is its point.
  It is only ever invoked through `OpsCenter.Runtime.QualityGate.fix/2`, which
  runs fixes sequentially (never in a parallel phase) and reports the
  working-tree paths that changed.

  A fix must stay mechanical: if repairing needs a judgment call (a
  migration name, which advisory to accept), keep it out of `fix/1` and let
  the step fail with instructions instead.
  """
  @callback fix(opts :: keyword()) :: result()

  @optional_callbacks fix: 1
end
