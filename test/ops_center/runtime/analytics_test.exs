defmodule OpsCenter.Runtime.AnalyticsTest.Page do
  @moduledoc false
  def init(opts), do: opts
  def call(conn, _opts), do: conn
end

defmodule OpsCenter.Runtime.AnalyticsTest.Live do
  @moduledoc false
  use Phoenix.LiveView

  def render(assigns), do: ~H"<p>hi</p>"
end

defmodule OpsCenter.Runtime.AnalyticsTest.Router do
  @moduledoc false
  use Phoenix.Router

  import Phoenix.LiveView.Router

  get("/posts/:slug", OpsCenter.Runtime.AnalyticsTest.Page, :show)
  live("/app/:id", OpsCenter.Runtime.AnalyticsTest.Live)
end

defmodule OpsCenter.Runtime.AnalyticsTest do
  @moduledoc """
  B-3242: in-app page views (dead renders + LiveView navigation), counted in
  ETS by route template, with daily-salted visitor hashes and no raw IP/UA kept
  or exported.
  """
  use OpsCenter.Runtime.ConnCase, async: false

  alias OpsCenter.Runtime.Analytics
  alias OpsCenter.Runtime.Analytics.Collector
  alias OpsCenter.Runtime.Analytics.Live
  alias OpsCenter.Runtime.Analytics.Plug
  alias OpsCenter.Runtime.AnalyticsTest.Router
  alias OpsCenter.Runtime.Metrics
  alias Phoenix.LiveView.Socket

  @browser "Mozilla/5.0 (X11; Linux x86_64) Gecko/20100101 Firefox/133.0"

  setup do
    put_app_env(Analytics, enabled: true)
    Analytics.rotate()
    :ok
  end

  describe "the store" do
    test "counts views per route and distinct visitors" do
      Analytics.record("/posts/:slug", {"203.0.113.7", @browser})
      Analytics.record("/posts/:slug", {"203.0.113.7", @browser})
      Analytics.record("/", {"198.51.100.2", @browser})

      assert %{views: %{"/posts/:slug" => 2, "/" => 1}, visitors: 2} = Analytics.snapshot()
    end

    test "is a no-op when disabled" do
      put_app_env(Analytics, enabled: false)
      Analytics.record("/", {"203.0.113.7", @browser})
      assert Analytics.snapshot() == %{views: %{}, visitors: 0, sites: %{}}
    end

    test "a new day clears the counts and the salt, so visitors are not linkable across days" do
      Analytics.record("/", {"203.0.113.7", @browser})
      [{{:visitor, nil, hash_day1}}] = :ets.match_object(:runtime_analytics, {{:visitor, nil, :_}})

      Analytics.rotate()
      assert Analytics.snapshot() == %{views: %{}, visitors: 0, sites: %{}}

      Analytics.record("/", {"203.0.113.7", @browser})
      [{{:visitor, nil, hash_day2}}] = :ets.match_object(:runtime_analytics, {{:visitor, nil, :_}})
      refute hash_day1 == hash_day2
    end

    test "no raw IP or user agent is stored" do
      Analytics.record("/", {"203.0.113.7", @browser})
      dump = inspect(:ets.tab2list(:runtime_analytics))
      refute dump =~ "203.0.113.7"
      refute dump =~ "Firefox"
    end

    test "routes are bounded: past 100 distinct routes, the rest count as other" do
      for i <- 1..105, do: Analytics.record("/r#{i}")
      views = Analytics.snapshot().views

      assert map_size(views) == 101
      assert views["other"] == 5
    end
  end

  describe "per-site counts (by_host)" do
    setup do
      put_app_env(Analytics, enabled: true, by_host: true)
      :ok
    end

    test "views and visitors are split per site, and the app-wide totals still add up" do
      Analytics.record("/posts/:slug", {"203.0.113.7", @browser}, "blog.example.org")
      Analytics.record("/posts/:slug", {"203.0.113.7", @browser}, "example.org")
      Analytics.record("/posts/:slug", {"198.51.100.2", @browser}, "EXAMPLE.org")

      assert %{
               views: %{"/posts/:slug" => 3},
               visitors: 2,
               sites: %{
                 "blog.example.org" => %{views: %{"/posts/:slug" => 1}, visitors: 1},
                 "example.org" => %{views: %{"/posts/:slug" => 2}, visitors: 2}
               }
             } = Analytics.snapshot()

      metrics = Collector.collect()
      assert %{name: "site_visitors", kind: :gauge, value: 2, scope: :replica, labels: %{site: "example.org"}} in metrics

      assert %{
               name: "site_page_views",
               kind: :gauge,
               value: 2,
               scope: :replica,
               labels: %{site: "example.org", route: "/posts/:slug"}
             } in metrics

      assert :ok = Metrics.validate_payload(Metrics.build_payload(metrics, DateTime.utc_now()))
    end

    test "spoofed Host headers cannot grow the table: past 50 sites, views count with no site" do
      for i <- 1..55, do: Analytics.record("/", nil, "spoof#{i}.example")
      snap = Analytics.snapshot()

      assert map_size(snap.sites) == 50
      assert snap.views["/"] == 55
    end

    test "the plug labels a view with the request host" do
      :get
      |> conn("https://example.org/posts/x")
      |> put_req_header("user-agent", @browser)
      |> put_private(:phoenix_router, Router)
      |> Plug.call([])
      |> put_resp_content_type("text/html")
      |> send_resp(200, "ok")

      assert %{sites: %{"example.org" => %{views: %{"/posts/:slug" => 1}}}} = Analytics.snapshot()
    end
  end

  describe "the plug (dead renders)" do
    defp page(path, opts \\ []) do
      conn =
        :get
        |> conn(path)
        |> put_req_header("user-agent", Keyword.get(opts, :ua, @browser))
        |> put_req_header("x-forwarded-for", "203.0.113.9, 10.0.0.1")
        |> put_private(:phoenix_router, Router)
        |> Plug.call([])
        |> put_resp_content_type(Keyword.get(opts, :type, "text/html"))

      send_resp(conn, Keyword.get(opts, :status, 200), "ok")
    end

    test "a successful HTML page counts under its route template" do
      page("/posts/hello")
      page("/posts/world")
      assert %{views: %{"/posts/:slug" => 2}, visitors: 1} = Analytics.snapshot()
    end

    test "errors, JSON, bots and LiveView routes do not count" do
      page("/posts/x", status: 404)
      page("/posts/x", type: "application/json")
      page("/posts/x", ua: "Mozilla/5.0 (compatible; Googlebot/2.1)")
      page("/posts/x", ua: "curl/8.5.0")
      page("/app/1")

      assert Analytics.snapshot().views == %{}
    end
  end

  describe "the LiveView hook" do
    # A connected root socket as LiveView builds it for mount.
    defp connected_socket(mounts) do
      %Socket{
        router: Router,
        transport_pid: self(),
        private: %{
          connect_params: %{"_mounts" => mounts},
          connect_info: %{
            user_agent: @browser,
            x_headers: [{"x-forwarded-for", "203.0.113.5"}],
            peer_data: %{address: {10, 0, 0, 1}}
          },
          lifecycle: %Phoenix.LiveView.Lifecycle{}
        }
      }
    end

    defp handle_params(socket, uri) do
      [hook] = socket.private.lifecycle.handle_params
      {:cont, _} = hook.function.(%{}, uri, socket)
    end

    test "the connected render and every navigation count, by route template" do
      {:cont, socket} = Live.on_mount(:default, %{}, %{}, connected_socket(0))

      handle_params(socket, "https://example.com/app/1")
      handle_params(socket, "https://example.com/app/2?tab=x")

      assert %{views: %{"/app/:id" => 2}, visitors: 1} = Analytics.snapshot()
    end

    test "a rejoin after a reconnect is not counted again" do
      {:cont, socket} = Live.on_mount(:default, %{}, %{}, connected_socket(1))
      assert socket.private.lifecycle.handle_params == []
    end

    test "a nested child LiveView is skipped, without touching its connect params" do
      socket = %{connected_socket(0) | parent_pid: self()}
      socket = put_in(socket.private, Map.delete(socket.private, :connect_params))
      assert {:cont, socket} = Live.on_mount(:default, %{}, %{}, socket)
      assert socket.private.lifecycle.handle_params == []
    end

    test "a view not mounted by the router is skipped" do
      socket = %{connected_socket(0) | router: nil}
      assert {:cont, _} = Live.on_mount(:default, %{}, %{}, socket)
    end

    test "the disconnected dead render is not counted" do
      socket = %{connected_socket(0) | transport_pid: nil}
      {:cont, socket} = Live.on_mount(:default, %{}, %{}, socket)
      assert socket.private.lifecycle.handle_params == []
    end
  end

  describe "the collector" do
    test "reports views and visitors as replica-scoped gauges, and nothing identifying" do
      Analytics.record("/posts/:slug", {"203.0.113.7", @browser})
      metrics = Collector.collect()

      assert %{name: "page_views", kind: :gauge, value: 1, scope: :replica, labels: %{route: "/posts/:slug"}} in metrics
      assert %{name: "visitors", kind: :gauge, value: 1, scope: :replica} in metrics

      payload = Metrics.build_payload(metrics, DateTime.utc_now())
      assert :ok = Metrics.validate_payload(payload)
      assert Enum.all?(payload["metrics"], &(&1["scope"] == "replica"))
      refute inspect(payload) =~ "203.0.113.7"
    end

    test "reports nothing before the first view of the day" do
      assert Collector.collect() == []
    end

    test "an unknown scope is rejected by the wire schema" do
      payload = Metrics.build_payload([%{name: "x_total", kind: :gauge, value: 1, scope: "global"}], DateTime.utc_now())
      assert {:error, reason} = Metrics.validate_payload(payload)
      assert reason =~ "scope"
    end
  end

  @tag :benchmark
  test "the hot path stays well under 50µs per view" do
    for _ <- 1..1_000, do: Analytics.record("/posts/:slug", {"203.0.113.7", @browser})
    {us, _} = :timer.tc(fn -> for _ <- 1..10_000, do: Analytics.record("/posts/:slug", {"203.0.113.7", @browser}) end)
    assert us / 10_000 < 50
  end
end
