defmodule OpsCenter.Xmpp.StanzaTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Xmpp.Stanza

  defp s(iodata), do: IO.iodata_to_binary(iodata)

  test "stream header targets the domain and opens the root" do
    out = s(Stanza.stream_header("chat.example.org"))
    assert out =~ ~s(to="chat.example.org")
    assert out =~ ~s(xmlns:stream="http://etherx.jabber.org/streams")
    assert out =~ ~s(version="1.0")
    refute out =~ "</stream:stream>"
  end

  test "SASL PLAIN encodes \\0user\\0pass" do
    out = s(Stanza.sasl_plain("agent-7", "s3cr3t"))
    assert out =~ ~s(mechanism="PLAIN")
    b64 = String.replace(out, ~r/.*>([^<]+)<.*/, "\\1")
    assert Base.decode64!(b64) == <<0>> <> "agent-7" <> <<0>> <> "s3cr3t"
  end

  test "bind IQ with and without a requested resource" do
    assert s(Stanza.bind_iq("iq-1")) =~ ~s(<iq type="set" id="iq-1">)
    assert s(Stanza.bind_iq("iq-1", "loop")) =~ "<resource>loop</resource>"
  end

  test "presence variants" do
    assert s(Stanza.presence()) == "<presence/>"
    dnd = s(Stanza.presence(show: :dnd, status: "awaiting approval"))
    assert dnd =~ "<show>dnd</show>"
    assert dnd =~ "<status>awaiting approval</status>"
  end

  test "message: chat vs groupchat, thread + origin-id for correlation" do
    chat = s(Stanza.message("a@d", "hi", type: :chat, id: "m1"))
    assert chat =~ ~s(type="chat")
    assert chat =~ ~s(id="m1")
    assert chat =~ "<body>hi</body>"

    gc = s(Stanza.message("room@conf", "hello", type: :groupchat, thread: "t1", origin_id: "o1"))
    assert gc =~ ~s(type="groupchat")
    assert gc =~ "<thread>t1</thread>"
    assert gc =~ ~s(<origin-id xmlns="urn:xmpp:sid:0" id="o1"/>)
  end

  test "muc_join sends directed presence with the MUC namespace" do
    out = s(Stanza.muc_join("room@conf", "deploy-bot"))
    assert out =~ ~s(to="room@conf/deploy-bot")
    assert out =~ ~s(<x xmlns="http://jabber.org/protocol/muc"/>)
  end

  test "text and attribute escaping" do
    assert Stanza.text("a < b & c > d") == "a &lt; b &amp; c &gt; d"
    # body content is escaped so markup in a message can't break the stream
    out = s(Stanza.message("a@d", "5 < 6 & <script>"))
    assert out =~ "5 &lt; 6 &amp; &lt;script&gt;"
    refute out =~ "<script>"
  end

  test "stream management stanzas (XEP-0198, wired up in WB)" do
    assert s(Stanza.sm_enable()) =~ ~s(<enable xmlns="urn:xmpp:sm:3" resume="true"/>)
    assert s(Stanza.sm_request()) == ~s(<r xmlns="urn:xmpp:sm:3"/>)
    assert s(Stanza.sm_ack(42)) == ~s(<a xmlns="urn:xmpp:sm:3" h="42"/>)
    assert s(Stanza.sm_resume("prev-123", 7)) == ~s(<resume xmlns="urn:xmpp:sm:3" previd="prev-123" h="7"/>)
  end
end
