defmodule OpsCenter.Runtime.Metrics.BeamCollector do
  @moduledoc """
  Built-in collector (B-3253): the BEAM basics every app reports from day one,
  so a project shows up in OpsCenter's metrics before it declares any of its own.
  Cheap reads of VM counters only.
  """

  @behaviour OpsCenter.Runtime.Metrics.Collector

  @impl true
  def collect do
    memory = :erlang.memory()
    {uptime_ms, _} = :erlang.statistics(:wall_clock)

    memory_metrics =
      for type <- [:total, :processes, :binary, :ets, :atom, :system] do
        %{name: "beam_memory_bytes", kind: :gauge, value: memory[type], unit: "bytes", labels: %{type: type}}
      end

    memory_metrics ++
      [
        %{name: "beam_process_count", kind: :gauge, value: :erlang.system_info(:process_count)},
        %{name: "beam_run_queue", kind: :gauge, value: run_queue()},
        %{name: "beam_schedulers_online", kind: :gauge, value: :erlang.system_info(:schedulers_online)},
        %{name: "beam_uptime_seconds", kind: :gauge, value: div(uptime_ms, 1000), unit: "seconds"}
      ]
  end

  defp run_queue do
    case :erlang.statistics(:run_queue_lengths_all) do
      list when is_list(list) -> Enum.sum(list)
      other when is_tuple(other) -> other |> Tuple.to_list() |> List.flatten() |> Enum.filter(&is_integer/1) |> Enum.sum()
      _ -> 0
    end
  end
end
