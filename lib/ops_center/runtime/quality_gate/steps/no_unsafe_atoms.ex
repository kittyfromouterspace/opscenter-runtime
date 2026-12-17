defmodule OpsCenter.Runtime.QualityGate.Steps.NoUnsafeAtoms do
  @moduledoc """
  Quality gate step: no `String.to_atom` in production code (atom-table
  exhaustion is a one-request DoS; `String.to_existing_atom` is safe and
  deliberately not matched).

  Ratchet via `config/quality_allowlist.txt` (category
  `no_unsafe_atoms`): pre-existing bounded uses (cookies from trusted
  config, node names from local state) are listed once with a reason in
  the allowlist comments; a use in a NEW file fails.

  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  alias OpsCenter.Runtime.QualityGate.Steps.Grep

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()

    case Grep.scan(root, ~r/String\.to_atom\(/, "no_unsafe_atoms", roots: Keyword.get(opts, :roots, ["lib"])) do
      :ok ->
        %{status: :ok, output: "OK: no String.to_atom usage", error: nil}

      {:error, hits} ->
        %{
          status: :error,
          output:
            Enum.join(hits, "\n") <>
              "\nFAIL: String.to_atom usage in files not covered by config/quality_allowlist.txt\n" <>
              "      Use String.to_existing_atom/1, or record the bounded use in the allowlist with a reason.",
          error: {:unsafe_atoms, length(hits)}
        }
    end
  end
end
