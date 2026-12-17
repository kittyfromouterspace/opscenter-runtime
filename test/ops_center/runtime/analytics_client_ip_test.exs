defmodule OpsCenter.Runtime.AnalyticsClientIpTest do
  use ExUnit.Case, async: false

  alias OpsCenter.Runtime.Analytics

  setup do
    prev = Application.get_env(:ops_center_runtime, Analytics)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ops_center_runtime, Analytics, prev),
        else: Application.delete_env(:ops_center_runtime, Analytics)
    end)

    Application.put_env(:ops_center_runtime, Analytics, [])
    :ok
  end

  test "takes the rightmost non-internal X-Forwarded-For hop, not a client-supplied leftmost one" do
    # client spoofs 198.51.100.66; the edge appended the real client 203.0.113.9
    assert Analytics.client_ip("198.51.100.66, 203.0.113.9, 10.0.0.1", {10, 0, 0, 2}, nil) == "203.0.113.9"
  end

  test "falls back to the socket peer when every hop is internal" do
    assert Analytics.client_ip("10.0.0.5, 192.168.1.1", {10, 0, 0, 2}, nil) == {10, 0, 0, 2}
    assert Analytics.client_ip(nil, {203, 0, 113, 7}, nil) == {203, 0, 113, 7}
  end

  test "ignores cf-connecting-ip unless explicitly trusted" do
    assert Analytics.client_ip("203.0.113.9", {10, 0, 0, 2}, "198.51.100.1") == "203.0.113.9"

    Application.put_env(:ops_center_runtime, Analytics, trust_cf_connecting_ip: true)
    assert Analytics.client_ip("203.0.113.9", {10, 0, 0, 2}, "198.51.100.1") == "198.51.100.1"
  end

  test "garbage hops are skipped" do
    assert Analytics.client_ip("not-an-ip, 203.0.113.9", {10, 0, 0, 2}, nil) == "203.0.113.9"
    assert Analytics.client_ip("203.0.113.9, unknown", {10, 0, 0, 2}, nil) == "203.0.113.9"
  end
end
