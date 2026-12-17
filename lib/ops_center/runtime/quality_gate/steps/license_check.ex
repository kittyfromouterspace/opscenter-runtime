defmodule OpsCenter.Runtime.QualityGate.Steps.LicenseCheck do
  @moduledoc """
  Quality gate step: the repo carries a LICENSE file.

  A redistributable repo without a license is legally unusable by
  anyone else, whatever the intent. This step checks only presence and
  non-emptiness — *which* license is the project's choice. Wired into
  `dev_checks` by `QualityGate.Best`.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts) do
    root = opts[:cwd] || File.cwd!()
    path = Path.join(root, "LICENSE")

    case File.read(path) do
      {:ok, content} when content != "" ->
        %{status: :ok, output: "OK: LICENSE present (#{byte_size(content)} bytes)", error: nil}

      _ ->
        %{
          status: :error,
          output:
            "FAIL: no (non-empty) LICENSE file at the repo root.\n" <>
              "      Add one (Apache-2.0 text + a NOTICE file is the fleet default for public repos).",
          error: :license_missing
        }
    end
  end
end
