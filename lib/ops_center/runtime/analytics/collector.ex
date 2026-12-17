defmodule OpsCenter.Runtime.Analytics.Collector do
  @moduledoc """
  Reports `OpsCenter.Runtime.Analytics`' counts through the metrics pusher
  (B-3242): `page_views{route}` and `visitors`, both views since UTC midnight
  on this replica, so `scope: "replica"` (OpsCenter sums across replicas).
  With `by_host: true` also `site_page_views{site,route}` and
  `site_visitors{site}`.

  Added to the pusher's collectors automatically when analytics is enabled.
  Reports nothing until the first view of the day.
  """

  @behaviour OpsCenter.Runtime.Metrics.Collector

  alias OpsCenter.Runtime.Analytics

  @impl true
  def collect do
    %{views: views, visitors: visitors, sites: sites} = Analytics.snapshot()

    if views == %{} do
      []
    else
      app = [
        %{name: "visitors", kind: :gauge, value: visitors, scope: :replica}
        | Enum.map(views, fn {route, n} -> view(n, %{route: route}) end)
      ]

      per_site =
        Enum.flat_map(sites, fn {site, %{views: v, visitors: n}} ->
          [
            %{name: "site_visitors", kind: :gauge, value: n, scope: :replica, labels: %{site: site}}
            | Enum.map(v, fn {route, count} ->
                %{
                  name: "site_page_views",
                  kind: :gauge,
                  value: count,
                  scope: :replica,
                  labels: %{site: site, route: label(route)}
                }
              end)
          ]
        end)

      # The wire schema allows 500 metrics a push; per-site series go first
      # to the cut, the app-wide totals never do.
      app ++ Enum.take(per_site, max(450 - length(app), 0))
    end
  end

  defp view(n, %{route: route}),
    do: %{name: "page_views", kind: :gauge, value: n, scope: :replica, labels: %{route: label(route)}}

  defp label(value), do: String.slice(value, 0, 128)
end
