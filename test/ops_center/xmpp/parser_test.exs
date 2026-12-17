defmodule OpsCenter.Xmpp.ParserTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Xmpp.Parser

  # Feed all chunks, collecting every event emitted across them.
  defp feed(chunks) do
    {parser, events} =
      Enum.reduce(chunks, {Parser.new(), []}, fn chunk, {p, acc} ->
        assert {:ok, p2, evs} = Parser.parse(p, chunk)
        {p2, acc ++ evs}
      end)

    {parser, events}
  end

  test "emits stream_start for the open root without waiting for it to close" do
    {_p, events} = feed(["<?xml version='1.0'?><stream:stream xmlns:stream='x' to='chat.example.org'>"])
    assert [{:stream_start, "stream:stream", attrs}] = events
    assert attrs["to"] == "chat.example.org"
  end

  test "lifts each completed top-level stanza out of the open stream" do
    {_p, events} =
      feed([
        "<stream:stream xmlns:stream='x'>",
        "<message to='a@d' type='chat'><body>hi</body></message>",
        "<presence/>"
      ])

    assert [{:stream_start, _, _}, {:stanza, msg}, {:stanza, presence}] = events

    assert {"message", %{"to" => "a@d", "type" => "chat"}, children} = msg
    assert Enum.any?(children, &match?({"body", _, ["hi"]}, &1))

    assert {"presence", %{}, []} = presence
  end

  test "reassembles a stanza split across chunk boundaries" do
    {_p, events} =
      feed([
        "<stream:stream xmlns:stream='x'><mess",
        "age to='a@d'><bo",
        "dy>chunked</body></mess",
        "age>"
      ])

    assert [{:stream_start, _, _}, {:stanza, {"message", %{"to" => "a@d"}, children}}] = events
    assert Enum.any?(children, &match?({"body", _, ["chunked"]}, &1))
  end

  test "ignores whitespace keepalives directly under the root" do
    {_p, events} = feed(["<stream:stream xmlns:stream='x'>", "\n  \n", "<presence/>"])
    assert [{:stream_start, _, _}, {:stanza, {"presence", _, _}}] = events
  end

  test "handles nested children (bind result shape)" do
    iq =
      "<iq type='result' id='iq-1'><bind xmlns='urn:ietf:params:xml:ns:xmpp-bind'>" <>
        "<jid>agent-7@chat.example.org/loop</jid></bind></iq>"

    {_p, events} = feed(["<stream:stream xmlns:stream='x'>", iq])
    assert [{:stream_start, _, _}, {:stanza, {"iq", %{"type" => "result"}, [bind]}}] = events
    assert {"bind", _, [{"jid", _, ["agent-7@chat.example.org/loop"]}]} = bind
  end

  test "emits stream_end when the root closes" do
    {_p, events} = feed(["<stream:stream xmlns:stream='x'>", "<presence/>", "</stream:stream>"])
    assert List.last(events) == :stream_end
  end

  test "decodes the five predefined XML entities in text" do
    {_p, events} =
      feed(["<stream:stream xmlns:stream='x'>", "<message><body>5 &lt; 6 &amp; ok</body></message>"])

    assert [_, {:stanza, {"message", _, [{"body", _, ["5 < 6 & ok"]}]}}] = events
  end
end
