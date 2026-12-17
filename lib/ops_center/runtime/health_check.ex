defmodule OpsCenter.Runtime.HealthCheck do
  @moduledoc """
  Behaviour for custom health checks.

  Implement this to add application-specific health checks to the
  `/health` endpoint. Checks run synchronously on each health check
  request, so they should be fast (< 1 second).

  ## Example

      defmodule MyApp.DbHealthCheck do
        @behaviour OpsCenter.Runtime.HealthCheck

        @impl true
        def check do
          case Ecto.Adapters.SQL.query(MyApp.Repo, "SELECT 1", []) do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, inspect(reason)}
          end
        end

        @impl true
        def name, do: "database"
      end
  """

  @doc "Run the health check. Return `:ok` or `{:error, reason}`."
  @callback check() :: :ok | {:error, String.t()}

  @doc "A short name for this check, used as the key in the health response."
  @callback name() :: String.t()
end
