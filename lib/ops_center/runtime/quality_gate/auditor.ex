defmodule OpsCenter.Runtime.QualityGate.Auditor do
  @moduledoc """
  The Discharge Nurse: audits the gate's own run.

  The CockroachLabs hospital's deepest insight is "audit the auditors" —
  every gate they added is followed by a gate that checks the previous gate
  actually ran. A quality gate that reports green because a step was SILENT
  is worse than no gate, because it still prints a tick.

  This module audits a completed `QualityGate.run/2` and returns findings:

    * `:missing_step` — a planned step produced no result row at all: it
      never ran, or it crashed before reporting. (A crashed step is
      rescued into an `:error` row by the runner, so a missing row means
      something worse — the step was never reached, e.g. a phase whose
      skip logic dropped it.)
    * `:verdict_mismatch` — the gate's aggregate status disagrees with its
      own rows (green despite an `:error`). An invariant, but one worth
      checking rather than assuming.
    * `:unhandled_error` — an `:error` row with no output: the step failed
      without saying why, so nobody can debug it from the log.
    * `:silent_step` — an `:ok` row with no output from a step that
      declared `audit: :strict`. This is the reviewer failure: the check
      claimed success but produced no evidence it checked anything.

  ## Why the substantive-output check is opt-in

  Many legitimate steps are silent on their green path — `mix compile` on
  a warm build prints nothing, `mix format --check-formatted` too. Failing
  those would make the auditor a false-positive generator that teams learn
  to ignore. Instead, a step that knows its green path still produces
  evidence opts in:

      {MyApp.Steps.Review, audit: :strict}

  and an empty success from it is a finding. Everything else is audited
  for presence and debugability only.

  ## Findings

  A finding is `%{severity: :error | :warning, step: name, kind: atom,
  detail: binary()}`. Any `:error` finding fails the gate; `:warning`
  findings are reported without failing it.
  """

  @typedoc "One audit finding."
  @type finding :: %{
          severity: :error | :warning,
          step: binary(),
          kind: atom(),
          detail: binary()
        }

  @doc """
  Audit a completed run.

  `planned` is the full list of step configs the gate intended to run
  (`QualityGate.phases/0` flattened), and `results` is the
  `%{step_name => result}` map from `run/2`.

  Returns the findings (empty when the run is clean).
  """
  @spec audit([module() | {module(), keyword()}], %{binary() => map()}, keyword()) :: [finding()]
  def audit(planned, results, opts \\ []) do
    names = Enum.map(planned, &step_name/1)

    []
    |> missing_steps(names, results)
    |> verdict_mismatch(results, opts)
    |> unhandled_errors(results)
    |> silent_steps(planned, results)
  end

  @doc "The name of the gate's own audit row (its log key)."
  @spec row_name() :: binary()
  def row_name, do: "auditor"

  # A planned step with no result row never ran (or was dropped by skip
  # logic without a record). Every skip the runner performs is recorded as
  # a :skip row, so an absent row is always suspicious.
  defp missing_steps(findings, names, results) do
    Enum.reduce(names, findings, fn name, acc ->
      if Map.has_key?(results, name) do
        acc
      else
        acc ++
          [
            %{
              severity: :error,
              step: name,
              kind: :missing_step,
              detail: "planned step produced no result row — it never ran"
            }
          ]
      end
    end)
  end

  # The aggregate must agree with the rows. `run/2` derives status from
  # the rows, so a mismatch means the derivation or the call-site is wrong
  # — a gate that says green with a red row is the silent failure this
  # auditor exists for.
  defp verdict_mismatch(findings, results, opts) do
    reported = Keyword.get(opts, :reported_status)

    derived =
      cond do
        Enum.any?(results, fn {_n, r} -> r.status == :error end) -> :failed
        results == %{} -> :failed
        true -> :ok
      end

    if reported && reported != derived do
      findings ++
        [
          %{
            severity: :error,
            step: row_name(),
            kind: :verdict_mismatch,
            detail: "gate reported #{inspect(reported)} but its own rows derive #{inspect(derived)}"
          }
        ]
    else
      findings
    end
  end

  # An :error with no output cannot be debugged from the log — the step
  # failed without saying why.
  defp unhandled_errors(findings, results) do
    Enum.reduce(results, findings, fn
      {name, %{status: :error, output: output}}, acc ->
        if String.trim(to_string(output)) == "" do
          acc ++
            [
              %{
                severity: :warning,
                step: name,
                kind: :unhandled_error,
                detail: "failed with no output — nothing to debug from the log"
              }
            ]
        else
          acc
        end

      _row, acc ->
        acc
    end)
  end

  # An :ok with no output from a strict-audited step: it claimed success
  # but produced no evidence it checked anything.
  defp silent_steps(findings, planned, results) do
    planned
    |> Enum.filter(fn step -> Keyword.get(step_opts(step), :audit) == :strict end)
    |> Enum.reduce(findings, fn step, acc ->
      name = step_name(step)

      case Map.get(results, name) do
        %{status: :ok, output: output} ->
          if String.trim(to_string(output)) == "" do
            acc ++
              [
                %{
                  severity: :error,
                  step: name,
                  kind: :silent_step,
                  detail: "passed with no output — success without evidence it checked anything"
                }
              ]
          else
            acc
          end

        _other ->
          acc
      end
    end)
  end

  # --- step-config helpers (mirrors the runner's) ---

  defp step_opts({_mod, opts}) when is_list(opts), do: opts
  defp step_opts(_mod), do: []

  defp step_name(step) do
    step
    |> step_mod()
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  end

  defp step_mod({mod, _opts}) when is_atom(mod), do: mod
  defp step_mod(mod) when is_atom(mod), do: mod
end
