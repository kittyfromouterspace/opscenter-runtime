if Code.ensure_loaded?(Phoenix.LiveView) do
  defmodule OpsCenter.Runtime.Analytics.Live do
    @moduledoc """
    `on_mount` hook that counts LiveView page views (B-3242; see
    `OpsCenter.Runtime.Analytics`), including navigation over the websocket that
    the edge never sees.

        live_session :default, on_mount: [OpsCenter.Runtime.Analytics.Live] do

    Counts each `handle_params` of a **connected** view: the first render
    after the websocket connects, then every `push_patch`; a `push_navigate`
    mounts the next view, which counts its own. The disconnected dead render
    is not counted (the connected mount follows it), and a rejoin after a
    reconnect (`_mounts > 0`) is not counted again.

    It can be attached app-wide (`on_mount` in the app's `live_view` macro):
    nested child LiveViews (`live_render`) and views not mounted by the router
    are skipped, and a failure inside the hook never affects the mount.

    Telling visitors apart needs the socket's `connect_info` to include
    `:peer_data`, `:user_agent` and `:x_headers`. Without them views are still
    counted, but no visitor is.
    """

    import Phoenix.LiveView

    alias OpsCenter.Runtime.Analytics
    alias OpsCenter.Runtime.Analytics.Bots

    def on_mount(_name, _params, _session, socket) do
      with true <- Analytics.enabled?(),
           true <- routed_root?(socket),
           true <- connected?(socket),
           true <- first_join?(socket),
           ua = connect_info(socket, :user_agent),
           false <- Bots.bot?(ua) do
        visitor = {client_ip(socket), ua}
        {:cont, attach_hook(socket, :runtime_analytics, :handle_params, &count(&1, &2, &3, visitor))}
      else
        _ -> {:cont, socket}
      end
    rescue
      # Counting must never break a mount.
      _ -> {:cont, socket}
    end

    # Only a LiveView mounted by the router has params to count and may read
    # connect params; a nested child (live_render) is part of its parent's page.
    defp routed_root?(%{parent_pid: nil, router: router}) when not is_nil(router), do: true
    defp routed_root?(_socket), do: false

    defp count(_params, uri, socket, visitor) do
      with %URI{path: path, host: host} <- URI.parse(uri),
           %{route: route} <- Phoenix.Router.route_info(socket.router, "GET", path || "/", host) do
        Analytics.record(route, visitor, if(Analytics.by_host?(), do: host))
      end

      {:cont, socket}
    rescue
      # Counting must never break a page.
      _ -> {:cont, socket}
    end

    defp first_join?(socket) do
      case get_connect_params(socket) do
        %{"_mounts" => n} when is_integer(n) and n > 0 -> false
        _ -> true
      end
    end

    defp connect_info(socket, key) do
      get_connect_info(socket, key)
    rescue
      _ -> nil
    end

    # Same rule as the plug: OpsCenter.Runtime.Analytics.client_ip/3.
    defp client_ip(socket) do
      headers = connect_info(socket, :x_headers) || []
      find = fn name -> Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end) end

      peer =
        case connect_info(socket, :peer_data) do
          %{address: address} -> address
          _ -> nil
        end

      Analytics.client_ip(find.("x-forwarded-for"), peer, find.("cf-connecting-ip"))
    end
  end
end
