defmodule OpsCenter.Runtime.QualityGate.Steps.Gitleaks do
  @moduledoc """
  Shared plumbing for the gitleaks steps (`SecretScan`,
  `SecretScanHistory`).

  Every scan runs with the consumer repo's `.gitleaks.toml` (upstream
  defaults extended, never replaced) and, when present,
  `.gitleaksignore` (reviewed history fingerprints), always `--redact`
  so a log never carries a secret value.

  Two refusals, both errors rather than skips:

    * no `gitleaks` binary — a secret scan that silently did not run
      reads exactly like one that found nothing;
    * no `.gitleaks.toml` — gitleaks would fall back to bare defaults
      without saying so, and every reviewed allowlist would turn into a
      red gate somewhere else, or custom rules would stop running.
  """

  @install_hint """
  gitleaks is not installed — see https://github.com/gitleaks/gitleaks#installing\
  """

  @doc "`:ok`, or an error step result naming how to install / what is missing."
  @spec preflight(Path.t()) :: :ok | OpsCenter.Runtime.QualityGate.Step.result()
  def preflight(root) do
    cond do
      System.find_executable("gitleaks") == nil ->
        %{status: :error, output: "FAIL: " <> @install_hint, error: :gitleaks_not_installed}

      not File.regular?(config_path(root)) ->
        %{
          status: :error,
          output: "FAIL: #{config_path(root)} is missing",
          error: :gitleaks_config_missing
        }

      true ->
        :ok
    end
  end

  @doc "The flags every scan passes (config, ignore file when present, redaction)."
  @spec common_args(Path.t()) :: [binary(), ...]
  def common_args(root) do
    ignore = Path.join(root, ".gitleaksignore")

    ignore_args =
      if File.regular?(ignore), do: ["--gitleaks-ignore-path", ignore], else: []

    [
      "--config",
      config_path(root)
    ] ++
      ignore_args ++
      [
        "--redact",
        "--verbose",
        "--no-banner",
        "--no-color"
      ]
  end

  defp config_path(root), do: Path.join(root, ".gitleaks.toml")
end
