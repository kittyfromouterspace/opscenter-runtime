defmodule OpsCenter.Runtime.Analytics.Plug do
  @moduledoc """
  Counts dead-rendered HTML pages served by ordinary controllers (B-3242; see
  `OpsCenter.Runtime.Analytics`). Mount it in the endpoint, before the router.

  The count happens in a `before_send` callback, once the router has matched:
  only `GET` requests answered 2xx with an HTML body count, keyed by the
  matched route template. LiveView routes are skipped (the
  `OpsCenter.Runtime.Analytics.Live` hook counts them once connected), and so are
  bot user agents. Costs nothing when analytics is disabled.
  """

  @behaviour Plug

  alias OpsCenter.Runtime.Analytics
  alias OpsCenter.Runtime.Analytics.Bots

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET"} = conn, _opts) do
    if Analytics.enabled?(), do: Plug.Conn.register_before_send(conn, &count/1), else: conn
  end

  def call(conn, _opts), do: conn

  @doc false
  def count(conn) do
    ua = header(conn, "user-agent")

    with true <- conn.status in 200..299,
         true <- html?(conn),
         false <- Bots.bot?(ua),
         {:ok, route} <- route(conn) do
      Analytics.record(route, {client_ip(conn), ua}, if(Analytics.by_host?(), do: conn.host))
    end

    conn
  rescue
    # Counting must never break a response.
    _ -> conn
  end

  defp html?(conn) do
    case Plug.Conn.get_resp_header(conn, "content-type") do
      [type | _] -> String.starts_with?(type, "text/html")
      [] -> false
    end
  end

  # The matched route's template, unless it is a LiveView route.
  defp route(conn) do
    with router when is_atom(router) and not is_nil(router) <- conn.private[:phoenix_router],
         true <- function_exported?(Phoenix.Router, :route_info, 4),
         %{route: route} = info <- Phoenix.Router.route_info(router, "GET", conn.request_path, conn.host),
         false <- live_route?(info) do
      {:ok, route}
    else
      _ -> :skip
    end
  end

  defp live_route?(%{plug: Phoenix.LiveView.Plug}), do: true
  defp live_route?(_), do: false

  @doc false
  def client_ip(conn) do
    Analytics.client_ip(header(conn, "x-forwarded-for"), conn.remote_ip, header(conn, "cf-connecting-ip"))
  end

  defp header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [value | _] when value != "" -> value
      _ -> nil
    end
  end
end
