defmodule OpsCenter.Xmpp.SMTest do
  # Pure XEP-0198 accounting (WB / B-532) — no socket, no live bus.
  use ExUnit.Case, async: true

  alias OpsCenter.Xmpp.SM

  test "a fresh state is disabled and not resumable" do
    sm = SM.new()
    refute SM.enabled?(sm)
    refute SM.resumable?(sm)
    assert SM.in_h(sm) == 0
    assert SM.pending(sm) == []
  end

  test "while disabled, tracking and counting are no-ops" do
    sm = SM.new()
    assert SM.track_outbound(sm, "x") == sm
    assert SM.note_inbound(sm) == sm
  end

  test "enable with a resume id makes it resumable and resets counters" do
    sm = SM.new() |> SM.track_outbound("stale") |> SM.enable("resume-abc")
    assert SM.enabled?(sm)
    assert SM.resumable?(sm)
    assert SM.resume_id(sm) == "resume-abc"
    assert SM.in_h(sm) == 0
    assert SM.pending(sm) == []
  end

  test "enable without a resume id is on for acking but not resumable" do
    sm = SM.enable(SM.new(), nil)
    assert SM.enabled?(sm)
    refute SM.resumable?(sm)
  end

  test "inbound handled-count increments once enabled" do
    sm = SM.new() |> SM.enable("r") |> SM.note_inbound() |> SM.note_inbound()
    assert SM.in_h(sm) == 2
  end

  test "outbound stanzas are buffered in order until acked" do
    sm =
      SM.new()
      |> SM.enable("r")
      |> SM.track_outbound("a")
      |> SM.track_outbound("b")
      |> SM.track_outbound("c")

    assert SM.pending(sm) == ["a", "b", "c"]
  end

  test "an ack drops the confirmed prefix, leaving the rest to replay" do
    sm =
      SM.new()
      |> SM.enable("r")
      |> SM.track_outbound("a")
      |> SM.track_outbound("b")
      |> SM.track_outbound("c")
      |> SM.ack(2)

    assert SM.pending(sm) == ["c"]
  end

  test "an ack covering everything empties the buffer" do
    sm =
      SM.new()
      |> SM.enable("r")
      |> SM.track_outbound("a")
      |> SM.track_outbound("b")
      |> SM.ack(2)

    assert SM.pending(sm) == []
  end

  test "an ack beyond what we've sent is harmless" do
    sm = SM.new() |> SM.enable("r") |> SM.track_outbound("a") |> SM.ack(9)
    assert SM.pending(sm) == []
  end

  test "sequence numbers survive an ack so later acks still line up (resume replay)" do
    # a,b acked; c,d still pending; a second ack for 3 must drop only c.
    sm =
      SM.new()
      |> SM.enable("r")
      |> SM.track_outbound("a")
      |> SM.track_outbound("b")
      |> SM.track_outbound("c")
      |> SM.track_outbound("d")
      |> SM.ack(2)
      |> SM.ack(3)

    assert SM.pending(sm) == ["d"]
  end
end
