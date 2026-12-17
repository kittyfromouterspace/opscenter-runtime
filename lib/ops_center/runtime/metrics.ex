defmodule OpsCenter.Runtime.Metrics do
  @moduledoc """
  The private metrics contract (B-3253): what an app reports about itself —
  BEAM health, and whatever business numbers it chooses (user tiers, revenue,
  searches, …) — and the one wire schema both ends enforce.

  ## Privacy is the design, not a setting

  Metrics are **pushed** to OpsCenter by `OpsCenter.Runtime.MetricsPusher`; no app
  serves them on an inbound endpoint (`OpsCenter.Runtime.MetricsPlug` is a
  pass-through unless explicitly enabled, B-3251). OpsCenter accepts a push only
  when it is authenticated by the project's own capability grant (the
  per-placement `HEARTBEAT_TOKEN`, B-1452) and takes the project from that grant,
  never from the payload — so a compromised tenant can neither read another
  project's numbers nor write them.

  ## Declaring metrics

      # config/runtime.exs (or config.exs)
      config :ops_center_runtime, :metrics_collectors, [MyApp.Metrics]

      defmodule MyApp.Metrics do
        @behaviour OpsCenter.Runtime.Metrics.Collector

        @impl true
        def collect do
          [
            %{name: "users_total", kind: :gauge, value: MyApp.Accounts.count()},
            %{name: "users", kind: :gauge, value: 42, labels: %{tier: "pro"}},
            %{name: "mrr_cents", kind: :gauge, value: 129_900, unit: "cents"}
          ]
        end
      end

  A collector must be cheap (it runs every push interval, under a timeout) and
  return aggregates only — never anything identifying a person.

  ## Shared KPI names

  Names are the app's own. These are conventions, so OpsCenter can chart the
  same KPI the same way across projects (B-3244):

    * `users_total` (gauge) — all accounts.
    * `users{tier=…}` (gauge) — accounts per plan/tier.
    * `signups_total` (counter) — accounts ever created.
    * `active_users{window=day|week|month}` (gauge) — distinct active users.
    * `mrr_cents` (gauge, unit `cents`) — monthly recurring revenue.

  Names starting `beam_` and `opscenter_` are reserved for the library's own
  collectors.

  ## Scope: one number for the app, or this replica's share

  Most business numbers are read from the app's database, so every replica
  reports the same value (`scope` omitted, or `"app"`): OpsCenter averages
  them. A number only this replica can see, such as page views counted in
  process memory (`OpsCenter.Runtime.Analytics`), sets `scope: "replica"`, and
  OpsCenter sums it across replicas.

  ## Wire schema (version 1)

      {"v": 1,
       "collected_at": "2026-11-29T13:00:00Z",
       "metrics": [{"name": "users", "kind": "gauge", "value": 42,
                    "unit": "count", "labels": {"tier": "pro"}}]}

  Bounds (`limits/0`) are enforced by `validate_payload/1` on BOTH sides: the
  pusher refuses to send what OpsCenter would reject, and OpsCenter rejects a
  push whole — never half-stores it.
  """

  @version 1
  @max_metrics 500
  @max_labels 8
  @max_label_value 128
  @max_unit 16
  @max_abs_value 1.0e18

  @name ~r/^[a-z][a-z0-9_]{1,63}$/
  @label_key ~r/^[a-z][a-z0-9_]{0,31}$/
  @unit ~r/^[A-Za-z%\/_]{1,16}$/

  @type kind :: :gauge | :counter
  @type metric :: %{
          required(:name) => String.t(),
          required(:kind) => kind() | String.t(),
          required(:value) => number(),
          optional(:unit) => String.t() | nil,
          optional(:scope) => :app | :replica | String.t(),
          optional(:labels) => map()
        }

  @doc "The schema version this library speaks."
  def version, do: @version

  @doc "The bounds both ends enforce."
  def limits do
    %{
      max_metrics: @max_metrics,
      max_labels: @max_labels,
      max_label_value: @max_label_value,
      max_unit: @max_unit,
      max_abs_value: @max_abs_value,
      max_body_bytes: 256 * 1024
    }
  end

  @doc """
  Build the wire payload (string keys, JSON-ready) from collected metrics.
  Normalises atoms and numbers in labels to strings; does not validate.
  """
  @spec build_payload([metric()], DateTime.t()) :: map()
  def build_payload(metrics, %DateTime{} = collected_at) do
    %{
      "v" => @version,
      "collected_at" => collected_at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "metrics" => Enum.map(metrics, &wire_metric/1)
    }
  end

  defp wire_metric(m) do
    m = Map.new(m, fn {k, v} -> {to_string(k), v} end)

    %{"name" => to_string(m["name"]), "kind" => to_string(m["kind"]), "value" => m["value"]}
    |> maybe_put("unit", m["unit"] && to_string(m["unit"]))
    |> maybe_put("labels", wire_labels(m["labels"]))
    |> maybe_put("scope", m["scope"] && to_string(m["scope"]))
  end

  defp wire_labels(nil), do: nil
  defp wire_labels(labels) when labels == %{}, do: nil

  defp wire_labels(labels) when is_map(labels) do
    Map.new(labels, fn {k, v} -> {to_string(k), label_value(v)} end)
  end

  defp wire_labels(other), do: other

  defp label_value(v) when is_binary(v), do: v
  defp label_value(v) when is_atom(v) or is_number(v), do: to_string(v)
  defp label_value(v), do: v

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  @doc """
  Validate a decoded (string-keyed) payload. `:ok`, or `{:error, reason}`
  naming the first problem — the whole payload is rejected on any one.
  """
  @spec validate_payload(term()) :: :ok | {:error, String.t()}
  def validate_payload(%{"v" => @version, "collected_at" => at, "metrics" => metrics}) when is_list(metrics) do
    with :ok <- validate_time(at),
         :ok <- validate_count(metrics),
         :ok <- validate_each(metrics) do
      validate_unique(metrics)
    end
  end

  def validate_payload(%{"v" => v}) when v != @version, do: {:error, "unsupported schema version #{inspect(v)}"}
  def validate_payload(_), do: {:error, "payload must be {v, collected_at, metrics[]}"}

  defp validate_time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, _, _} -> :ok
      _ -> {:error, "collected_at is not ISO 8601"}
    end
  end

  defp validate_time(_), do: {:error, "collected_at is not ISO 8601"}

  defp validate_count(metrics) when length(metrics) > @max_metrics,
    do: {:error, "more than #{@max_metrics} metrics in one push"}

  defp validate_count(_), do: :ok

  defp validate_each(metrics) do
    metrics
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {m, i}, :ok ->
      case validate_metric(m) do
        :ok -> {:cont, :ok}
        {:error, why} -> {:halt, {:error, "metric #{i} (#{name_hint(m)}): #{why}"}}
      end
    end)
  end

  defp name_hint(%{"name" => n}) when is_binary(n), do: String.slice(n, 0, 64)
  defp name_hint(_), do: "?"

  @doc "Validate one wire metric (string keys)."
  @spec validate_metric(term()) :: :ok | {:error, String.t()}
  def validate_metric(%{"name" => name, "kind" => kind, "value" => value} = m) do
    cond do
      not (is_binary(name) and Regex.match?(@name, name)) ->
        {:error, "name must match #{Regex.source(@name)}"}

      kind not in ["gauge", "counter"] ->
        {:error, "kind must be gauge or counter"}

      not is_number(value) ->
        {:error, "value must be a number"}

      abs(value) > @max_abs_value ->
        {:error, "value out of range"}

      kind == "counter" and value < 0 ->
        {:error, "a counter cannot be negative"}

      true ->
        with :ok <- validate_unit(m["unit"]),
             :ok <- validate_scope(m["scope"]),
             do: validate_labels(m["labels"])
    end
  end

  def validate_metric(_), do: {:error, "needs name, kind and value"}

  defp validate_unit(nil), do: :ok

  defp validate_unit(unit) when is_binary(unit) do
    if Regex.match?(@unit, unit), do: :ok, else: {:error, "unit must match #{Regex.source(@unit)}"}
  end

  defp validate_unit(_), do: {:error, "unit must be a string"}

  defp validate_scope(nil), do: :ok
  defp validate_scope(scope) when scope in ["app", "replica"], do: :ok
  defp validate_scope(_), do: {:error, "scope must be app or replica"}

  defp validate_labels(nil), do: :ok

  defp validate_labels(labels) when is_map(labels) do
    cond do
      map_size(labels) > @max_labels ->
        {:error, "more than #{@max_labels} labels"}

      Enum.any?(labels, fn {k, _} -> not (is_binary(k) and Regex.match?(@label_key, k)) end) ->
        {:error, "label keys must match #{Regex.source(@label_key)}"}

      Enum.any?(labels, fn {_, v} -> not (is_binary(v) and String.length(v) <= @max_label_value) end) ->
        {:error, "label values must be strings of at most #{@max_label_value} characters"}

      true ->
        :ok
    end
  end

  defp validate_labels(_), do: {:error, "labels must be an object"}

  # One series per (name, labels) per push — two values for the same series
  # would make the stored one depend on order.
  defp validate_unique(metrics) do
    keys = Enum.map(metrics, &{&1["name"], &1["labels"] || %{}})

    if length(Enum.uniq(keys)) == length(keys),
      do: :ok,
      else: {:error, "duplicate series (same name and labels) in one push"}
  end
end
