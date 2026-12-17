defmodule OpsCenter.Runtime.ConnCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  using do
    quote do
      use OpsCenter.Runtime.ConfigCase

      import OpsCenter.Runtime.ConnCase
      import Plug.Conn
      import Plug.Test
    end
  end

  def json_response(conn) do
    Jason.decode!(conn.resp_body)
  end
end
