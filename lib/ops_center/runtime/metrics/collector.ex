defmodule OpsCenter.Runtime.Metrics.Collector do
  @moduledoc """
  A source of metrics for `OpsCenter.Runtime.MetricsPusher` (B-3253).

  `collect/0` returns aggregates only (see `OpsCenter.Runtime.Metrics` for the
  metric shape, the shared KPI names and the bounds). It runs once per push
  interval in its own process under a timeout: a collector that raises, exits
  or is too slow is skipped for that push and counted in
  `opscenter_collector_errors{collector=…}` — it never delays or breaks the others,
  the push, or the app.
  """

  @callback collect() :: [OpsCenter.Runtime.Metrics.metric()]
end
