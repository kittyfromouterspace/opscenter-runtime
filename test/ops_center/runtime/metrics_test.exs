defmodule OpsCenter.Runtime.MetricsTest do
  @moduledoc "B-3253: the wire schema both the pusher and OpsCenter enforce."

  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.Metrics

  @now ~U[2026-11-29 13:00:00Z]

  defp payload(metrics), do: Metrics.build_payload(metrics, @now)

  describe "build_payload/2" do
    test "string-keyed, versioned, labels normalised to strings" do
      p = payload([%{name: "users", kind: :gauge, value: 42, labels: %{tier: :pro, rank: 1}}])

      assert p == %{
               "v" => 1,
               "collected_at" => "2026-11-29T13:00:00Z",
               "metrics" => [
                 %{"name" => "users", "kind" => "gauge", "value" => 42, "labels" => %{"tier" => "pro", "rank" => "1"}}
               ]
             }
    end

    test "empty labels and a nil unit are omitted" do
      assert %{"metrics" => [m]} = payload([%{name: "users_total", kind: :gauge, value: 1, labels: %{}, unit: nil}])
      refute Map.has_key?(m, "labels")
      refute Map.has_key?(m, "unit")
    end
  end

  describe "validate_payload/1" do
    test "a valid payload passes" do
      assert :ok =
               Metrics.validate_payload(
                 payload([
                   %{name: "users_total", kind: :gauge, value: 10},
                   %{name: "users", kind: :gauge, value: 3, labels: %{tier: "pro"}},
                   %{name: "users", kind: :gauge, value: 7, labels: %{tier: "free"}},
                   %{name: "mrr_cents", kind: :gauge, value: 129_900, unit: "cents"},
                   %{name: "signups_total", kind: :counter, value: 99.0}
                 ])
               )
    end

    test "the BEAM collector's own output is valid" do
      assert :ok = Metrics.validate_payload(payload(OpsCenter.Runtime.Metrics.BeamCollector.collect()))
    end

    for {label, metric, why} <- [
          {"bad name", %{name: "Users-Total", kind: :gauge, value: 1}, "name must match"},
          {"one-char name", %{name: "u", kind: :gauge, value: 1}, "name must match"},
          {"bad kind", %{name: "users", kind: :histogram, value: 1}, "kind must be"},
          {"non-number", %{name: "users", kind: :gauge, value: "1"}, "must be a number"},
          {"huge value", %{name: "users", kind: :gauge, value: 1.0e19}, "out of range"},
          {"negative counter", %{name: "signups_total", kind: :counter, value: -1}, "cannot be negative"},
          {"bad unit", %{name: "users", kind: :gauge, value: 1, unit: "a b"}, "unit must match"},
          {"bad label key", %{name: "users", kind: :gauge, value: 1, labels: %{"Tier" => "x"}}, "label keys"},
          {"long label value", %{name: "users", kind: :gauge, value: 1, labels: %{tier: String.duplicate("x", 129)}},
           "label values"},
          {"too many labels", %{name: "users", kind: :gauge, value: 1, labels: Map.new(1..9, &{"l#{&1}", "v"})},
           "more than 8 labels"}
        ] do
      test "rejects #{label}" do
        assert {:error, reason} = Metrics.validate_payload(payload([unquote(Macro.escape(metric))]))
        assert reason =~ unquote(why)
        assert reason =~ "metric 0"
      end
    end

    test "rejects the whole push for one bad metric (never half-stored)" do
      assert {:error, _} =
               Metrics.validate_payload(
                 payload([%{name: "users_total", kind: :gauge, value: 1}, %{name: "BAD", kind: :gauge, value: 1}])
               )
    end

    test "rejects more than 500 metrics" do
      metrics = for i <- 1..501, do: %{name: "m_#{i}", kind: :gauge, value: i}
      assert {:error, reason} = Metrics.validate_payload(payload(metrics))
      assert reason =~ "more than 500"
    end

    test "rejects the same series twice in one push" do
      assert {:error, reason} =
               Metrics.validate_payload(
                 payload([
                   %{name: "users", kind: :gauge, value: 1, labels: %{tier: "pro"}},
                   %{name: "users", kind: :gauge, value: 2, labels: %{tier: "pro"}}
                 ])
               )

      assert reason =~ "duplicate series"
    end

    test "rejects other versions and shapes" do
      assert {:error, reason} = Metrics.validate_payload(%{"v" => 2, "collected_at" => "x", "metrics" => []})
      assert reason =~ "unsupported schema version"
      assert {:error, _} = Metrics.validate_payload(%{"metrics" => []})
      assert {:error, _} = Metrics.validate_payload(%{"v" => 1, "collected_at" => "yesterday", "metrics" => []})
    end
  end
end
