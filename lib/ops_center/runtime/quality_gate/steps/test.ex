defmodule OpsCenter.Runtime.QualityGate.Steps.Test do
  @moduledoc """
  Quality gate step: the full test suite (`mix test`, plus `opts[:args]`
  when a caller wants to pass e.g. `--failed`).

  No MIX_ENV override: `mix test` selects the test env itself, and the
  gate wrapper (`mix run --no-start`) holds no DB session while the suite
  brings up its own.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Shell

  @impl true
  def run(opts) do
    args = ["test" | Keyword.get(opts, :args, [])]

    env =
      case Keyword.get(opts, :env) do
        m when is_map(m) -> m
        _ -> %{}
      end

    Shell.run("mix", args, cd: opts[:cwd], env: env)
  end
end
