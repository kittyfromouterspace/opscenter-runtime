defmodule OpsCenter.Runtime.Cluster.Connector do
  @moduledoc """
  Lean libcluster replacement: reads `CLUSTER_NODES` from the env and
  retries `Node.connect/1` on a fixed cadence until every peer is up.

  The env var is a comma-separated list of node names, e.g.
  `my_app@10.0.0.11,my_app@10.0.0.12`. Self is skipped. Already
  connected peers are skipped. Failures log at debug; successes at info.

  If `CLUSTER_NODES` is missing/empty the GenServer returns `:ignore`,
  so non-clustered apps pay zero runtime cost.
  """

  use GenServer

  require Logger

  @poll_ms 5_000

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    case configured_peers() do
      [] ->
        :ignore

      peers ->
        Logger.info("[ops_center_runtime] starting, peers=#{inspect(peers)} self=#{Node.self()}")
        Process.send_after(self(), :tick, 0)
        {:ok, %{peers: peers}}
    end
  end

  @impl true
  def handle_info(:tick, %{peers: peers} = state) do
    self_node = Node.self()
    connected = Node.list()

    Enum.each(peers, fn p ->
      cond do
        p == self_node ->
          :ok

        p in connected ->
          :ok

        true ->
          if Node.connect(p) do
            Logger.info("[ops_center_runtime] connected #{p}")
          else
            Logger.debug("[ops_center_runtime] retry #{p}")
          end
      end
    end)

    Process.send_after(self(), :tick, @poll_ms)
    {:noreply, state}
  end

  defp configured_peers do
    case System.get_env("CLUSTER_NODES") do
      nil ->
        []

      "" ->
        []

      str ->
        str
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&String.to_atom/1)
    end
  end
end
