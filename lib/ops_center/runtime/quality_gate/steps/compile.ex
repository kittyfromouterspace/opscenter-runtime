defmodule OpsCenter.Runtime.QualityGate.Steps.Compile do
  @moduledoc """
  Quality gate step: `mix compile --warnings-as-errors`.

  The only globally blocking step — nothing downstream can say anything
  meaningful about code that does not compile. No MIX_ENV override by
  default (dev, not test: dev-only tooling deps — sobelow, mix_audit —
  share this build, and a test-env compile makes them "could not be
  found" in later steps). Pass `env: %{"MIX_ENV" => "test"}` in step opts
  to override per repo.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    # opts[:env] from the runner is an env NAME atom (:test/:dev), not a
    # shell env map — only honour explicit map overrides, else inherit
    # the gate process's MIX_ENV (dev, so dev-only tooling deps compile).
    env =
      case Keyword.get(opts, :env) do
        m when is_map(m) -> m
        _ -> %{}
      end

    Shell.run("mix", ["compile", "--warnings-as-errors"], cd: opts[:cwd], env: env)
  end
end
