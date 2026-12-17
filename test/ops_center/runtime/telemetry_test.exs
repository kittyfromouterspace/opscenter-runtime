defmodule OpsCenter.Runtime.TelemetryTest do
  use ExUnit.Case, async: true

  test "span returns the function result and emits telemetry span events" do
    test_pid = self()
    ref = make_ref()

    :ok =
      :telemetry.attach_many(
        "ops-center-runtime-telemetry-test-#{inspect(ref)}",
        [
          [:ops_center_runtime, :example, :start],
          [:ops_center_runtime, :example, :stop]
        ],
        &__MODULE__.handle_event/4,
        {test_pid, ref}
      )

    try do
      assert OpsCenter.Runtime.Telemetry.span([:ops_center_runtime, :example], %{request_id: "abc"}, fn -> :done end) ==
               :done

      assert_receive {^ref, [:ops_center_runtime, :example, :start], start_measurements, %{request_id: "abc"}}
      assert is_integer(start_measurements.system_time)

      assert_receive {^ref, [:ops_center_runtime, :example, :stop], stop_measurements, stop_metadata}
      assert is_integer(stop_measurements.duration)
      assert is_reference(stop_metadata.telemetry_span_context)
    after
      :telemetry.detach("ops-center-runtime-telemetry-test-#{inspect(ref)}")
    end
  end

  def handle_event(event, measurements, metadata, {test_pid, ref}) do
    send(test_pid, {ref, event, measurements, metadata})
  end
end
