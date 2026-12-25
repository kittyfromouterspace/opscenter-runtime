defmodule OpsCenter.Runtime.StagePlug do
  @moduledoc """
  B-26: the TEST banner and `[TEST] ` tab title on every HTML page of a test
  site (`OpsCenter.Runtime.Stage`). Put it in the endpoint, before the router:

      plug OpsCenter.Runtime.StagePlug

  Only complete `text/html` responses that aren't already encoded (gzip,
  br) are rewritten; chunked and file responses pass through. In
  production it does nothing.
  """

  @behaviour Plug

  import Plug.Conn

  alias OpsCenter.Runtime.Stage

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if Stage.test?(), do: register_before_send(conn, &rewrite/1), else: conn
  end

  defp rewrite(%Plug.Conn{state: :set, resp_body: body} = conn) when not is_nil(body) do
    if html?(conn) and get_resp_header(conn, "content-encoding") == [] do
      out = Stage.inject(IO.iodata_to_binary(body))
      conn = %{conn | resp_body: out}

      case get_resp_header(conn, "content-length") do
        [] -> conn
        _ -> put_resp_header(conn, "content-length", Integer.to_string(byte_size(out)))
      end
    else
      conn
    end
  end

  defp rewrite(conn), do: conn

  defp html?(conn) do
    Enum.any?(get_resp_header(conn, "content-type"), &String.starts_with?(&1, "text/html"))
  end
end
