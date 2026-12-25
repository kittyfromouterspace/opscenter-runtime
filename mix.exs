defmodule OpsCenter.Runtime.MixProject do
  use Mix.Project

  def project do
    [
      app: :ops_center_runtime,
      version: "1.4.0",
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {OpsCenter.Runtime.Application, []},
      # :os_mon removed (2026-06-05): its cpu_sup/memsup port programs die under
      # heavy load and os_mon restart-escalates, crashing the whole BEAM — the
      # fleet-wide version of the fusebox build-pipeline crash-loop. HeartbeatSender
      # now reads disk/mem from /proc + df instead. See B-095.
      extra_applications: [:logger, :inets, :ssl, :crypto]
    ]
  end

  defp deps do
    [
      {:plug, "~> 1.14"},
      {:jason, "~> 1.2"},
      {:telemetry, "~> 1.0"},
      # B-531: pure-Elixir SAX parser for the XMPP c2s streaming client
      # (OpsCenter.Xmpp). Deliberately NOT fast_xml/exml — no C NIF, no BEAM-crash
      # blast radius (the reason Romeo was rejected; xmpp-agent-integration §1).
      {:saxy, "~> 1.5"},
      {:phoenix_pubsub, "~> 2.1", optional: true},
      {:phoenix_live_view, "~> 1.0", optional: true},
      # Rust-free on purpose: no rustler dep, no native/ crate, so every
      # project that embeds this library builds without a Rust toolchain.
      {:styler, ">= 0.11.0", only: [:dev, :test], runtime: false}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
