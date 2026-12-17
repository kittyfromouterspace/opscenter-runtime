defmodule OpsCenter.Runtime.Analytics do
  @moduledoc """
  In-app page views, including LiveView navigation (B-3242).

  The edge (HAProxy) sees requests, not pages: once a LiveView app has loaded,
  navigation runs over one websocket and never reaches the access log. This
  module counts what users actually look at, inside the app, and reports it
  through the private metrics pusher (`OpsCenter.Runtime.MetricsPusher`).

  ## What is counted

    * `OpsCenter.Runtime.Analytics.Plug` counts successful HTML GETs served by
      ordinary controllers (dead renders). It skips LiveView routes, because
      the hook counts those.
    * `OpsCenter.Runtime.Analytics.Live` (an `on_mount` hook) counts every
      `handle_params` of a connected LiveView: the first render after the
      websocket connects, each `push_patch` and each `push_navigate`.
      Reconnects of the same view are not counted again. A client without
      JavaScript never connects, so for LiveView routes this also drops most
      crawlers.

  Views are keyed by **route template** (`/posts/:slug`), never the raw path,
  so the count is bounded by the router (at most 100 routes; the rest are
  `other`).

  ## Privacy

  Nothing leaves the process except counts. A visitor is
  `sha256(daily_salt ‖ ip ‖ user_agent)`, truncated to 8 bytes and kept in
  memory only for the current UTC day. The salt is random, held in memory,
  replaced at midnight and never persisted or exported, so visitor hashes
  cannot be linked across days or replicas. Raw IPs and user agents are never
  stored. User agents that look like bots (`Analytics.Bots`) are not counted.

  ## Reported metrics (scope `replica`: OpsCenter sums across replicas)

    * `page_views{route}` (gauge): views since UTC midnight on this replica.
    * `visitors` (gauge): distinct visitors since UTC midnight on this
      replica. Summed across replicas, this is an upper bound when one
      visitor reaches several replicas.

  A replica restart resets its counts for the rest of the day.

  ## Enabling

      # config/config.exs
      config :ops_center_runtime, OpsCenter.Runtime.Analytics, enabled: true

      # endpoint.ex, before the router
      plug OpsCenter.Runtime.Analytics.Plug

      # router.ex
      live_session :default, on_mount: [OpsCenter.Runtime.Analytics.Live] do

      # endpoint.ex: the hook needs the peer and user agent to tell visitors apart
      socket "/live", Phoenix.LiveView.Socket,
        websocket: [connect_info: [:peer_data, :user_agent, :x_headers, session: @session_options]]

  An app serving several sites from one release (e.g. a multi-site platform) adds
  `by_host: true`: views and visitors are then also reported per site, with a
  `site` label holding the request host (at most 50 sites a day; any further
  host counts with no site).

  When disabled, the plug and the hook do nothing, the collector reports
  nothing, and no table is written.
  """

  use GenServer

  @table :runtime_analytics
  @max_routes 100
  @max_visitors 200_000
  @max_sites 50
  @salt_key {__MODULE__, :salt}

  @doc "Whether page-view counting is switched on for this app."
  @spec enabled?() :: boolean()
  def enabled? do
    :ops_center_runtime |> Application.get_env(__MODULE__, []) |> Keyword.get(:enabled, false) == true
  end

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The visitor's address for counting: the rightmost `X-Forwarded-For` hop
  that is not on an internal network (edge proxies append the real client
  on the right, so anything left of it is client-supplied and spoofable),
  else the socket `peer`. `cf-connecting-ip` is used only with
  `trust_cf_connecting_ip: true` (set it when every request really passes
  Cloudflare; otherwise any client can send that header).
  """
  @spec client_ip(String.t() | nil, term(), String.t() | nil) :: String.t() | term()
  def client_ip(forwarded_for, peer, cf_connecting_ip) do
    trust_cf? =
      :ops_center_runtime |> Application.get_env(__MODULE__, []) |> Keyword.get(:trust_cf_connecting_ip, false) == true

    cond do
      trust_cf? and is_binary(cf_connecting_ip) and cf_connecting_ip != "" -> cf_connecting_ip
      hop = rightmost_external_hop(forwarded_for) -> hop
      true -> peer
    end
  end

  defp rightmost_external_hop(nil), do: nil

  defp rightmost_external_hop(chain) do
    chain
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reverse()
    |> Enum.find(fn hop ->
      case :inet.parse_address(String.to_charlist(hop)) do
        {:ok, ip} -> not OpsCenter.Runtime.InternalNetwork.internal?(ip)
        _ -> false
      end
    end)
  end

  @doc """
  Whether views are also split per site (the request host), for apps that
  serve several sites from one release (e.g. a multi-site platform). Off by default.
  """
  @spec by_host?() :: boolean()
  def by_host? do
    :ops_center_runtime |> Application.get_env(__MODULE__, []) |> Keyword.get(:by_host, false) == true
  end

  @doc """
  Count one view of `route`. `visitor` is `{ip, user_agent}` (either may be
  nil) or nil when unknown; it is hashed with the day's salt and discarded.
  `site` is the host when `by_host?/0`, else nil. A no-op when analytics is
  disabled or the store is not running.
  """
  @spec record(String.t(), {term(), term()} | nil, String.t() | nil) :: :ok
  def record(route, visitor \\ nil, site \\ nil) when is_binary(route) do
    if enabled?() and :ets.whereis(@table) != :undefined do
      site = bounded_site(site)
      {site, route} = bounded_route(site, route)
      :ets.update_counter(@table, {:views, site, route}, 1, {{:views, site, route}, 0})
      count_visitor(visitor, site)
    end

    :ok
  end

  # A Host header is client-controlled: at most @max_sites distinct sites a
  # day; any further one counts with no site.
  defp bounded_site(nil), do: nil

  defp bounded_site(site) when is_binary(site) do
    site = site |> String.downcase() |> String.slice(0, 128)

    cond do
      :ets.member(@table, {:site, site}) ->
        site

      :ets.update_counter(@table, :sites, {2, 0}, {:sites, 0}) >= @max_sites ->
        nil

      :ets.insert_new(@table, {{:site, site}}) ->
        :ets.update_counter(@table, :sites, 1)
        site

      true ->
        site
    end
  end

  defp bounded_site(_), do: nil

  defp bounded_route(site, route) do
    cond do
      :ets.member(@table, {:views, site, route}) ->
        {site, route}

      :ets.update_counter(@table, :routes, {2, 0}, {:routes, 0}) >= @max_routes ->
        {nil, "other"}

      :ets.insert_new(@table, {{:views, site, route}, 0}) ->
        :ets.update_counter(@table, :routes, 1)
        {site, route}

      # Another process registered it first.
      true ->
        {site, route}
    end
  end

  defp count_visitor(nil, _site), do: :ok
  defp count_visitor({nil, nil}, _site), do: :ok

  defp count_visitor({ip, ua}, site) do
    hash = :sha256 |> :crypto.hash([salt(), to_string_safe(ip), 0, to_string_safe(ua)]) |> binary_part(0, 8)

    if :ets.update_counter(@table, :visitor_entries, {2, 0}, {:visitor_entries, 0}) < @max_visitors do
      count_unique({:visitor, nil, hash}, :visitors)
      if site, do: count_unique({:visitor, site, hash}, {:visitors, site})
    end

    :ok
  end

  defp count_unique(key, counter) do
    if :ets.insert_new(@table, {key}) do
      :ets.update_counter(@table, :visitor_entries, 1, {:visitor_entries, 0})
      :ets.update_counter(@table, counter, 1, {counter, 0})
    end
  end

  defp to_string_safe(nil), do: ""
  defp to_string_safe(v) when is_binary(v), do: v
  defp to_string_safe(v) when is_tuple(v), do: v |> :inet.ntoa() |> to_string()
  defp to_string_safe(v), do: to_string(v)

  defp salt do
    case :persistent_term.get(@salt_key, nil) do
      nil -> ""
      salt -> salt
    end
  end

  @doc """
  The counts so far today on this replica:
  `%{views: %{route => n}, visitors: n, sites: %{site => %{views: %{route => n}, visitors: n}}}`.
  `views` and `visitors` are for the whole app; `sites` is filled only when
  `by_host?/0`.
  """
  @spec snapshot() :: map()
  def snapshot do
    if :ets.whereis(@table) == :undefined do
      %{views: %{}, visitors: 0, sites: %{}}
    else
      rows = :ets.match(@table, {{:views, :"$1", :"$2"}, :"$3"})

      views =
        Enum.reduce(rows, %{}, fn [_site, route, n], acc -> Map.update(acc, route, n, &(&1 + n)) end)

      sites =
        rows
        |> Enum.reject(fn [site, _, _] -> is_nil(site) end)
        |> Enum.group_by(fn [site, _, _] -> site end, fn [_, route, n] -> {route, n} end)
        |> Map.new(fn {site, pairs} -> {site, %{views: Map.new(pairs), visitors: counter({:visitors, site})}} end)

      %{views: views, visitors: counter(:visitors), sites: sites}
    end
  end

  defp counter(key) do
    case :ets.lookup(@table, key) do
      [{^key, n}] -> n
      [] -> 0
    end
  end

  @doc false
  # Start a new day: drop every count and visitor hash, draw a new salt.
  def rotate, do: GenServer.call(__MODULE__, :rotate)

  # --- server -----------------------------------------------------------------

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true, read_concurrency: true])
    new_salt()
    schedule_midnight(Keyword.get(opts, :now, DateTime.utc_now()))
    {:ok, %{}}
  end

  @impl true
  def handle_call(:rotate, _from, state) do
    do_rotate()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:midnight, state) do
    do_rotate()
    schedule_midnight(DateTime.utc_now())
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp do_rotate do
    :ets.delete_all_objects(@table)
    new_salt()
  end

  defp new_salt, do: :persistent_term.put(@salt_key, :crypto.strong_rand_bytes(32))

  defp schedule_midnight(now) do
    next = DateTime.new!(Date.add(DateTime.to_date(now), 1), ~T[00:00:00], "Etc/UTC")
    Process.send_after(self(), :midnight, max(DateTime.diff(next, now, :millisecond), 1_000))
  end
end
