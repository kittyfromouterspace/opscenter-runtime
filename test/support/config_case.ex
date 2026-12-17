defmodule OpsCenter.Runtime.ConfigCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  using do
    quote do
      import OpsCenter.Runtime.ConfigCase
    end
  end

  setup do
    app_env = Application.get_all_env(:ops_center_runtime)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:ops_center_runtime) do
        Application.delete_env(:ops_center_runtime, key, persistent: false)
      end

      for {key, value} <- app_env do
        Application.put_env(:ops_center_runtime, key, value)
      end

      :persistent_term.erase(OpsCenter.Runtime.Secrets)
    end)

    :ok
  end

  def put_app_env(key, value) do
    Application.put_env(:ops_center_runtime, key, value)
  end
end
