defmodule OpsCenter.Runtime.SyslogLoggerTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Runtime.SyslogLogger

  test "route_gateway extracts Linux default route gateway" do
    route_table = """
    Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT
    eth0 00000000 0101A8C0 0003 0 0 0 00000000 0 0 0
    """

    assert SyslogLogger.route_gateway(route_table) == "192.168.1.1"
  end

  test "route_gateway returns nil without a default gateway" do
    route_table = """
    Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT
    eth0 0001A8C0 00000000 0001 0 0 0 00FFFFFF 0 0 0
    """

    assert SyslogLogger.route_gateway(route_table) == nil
  end
end
