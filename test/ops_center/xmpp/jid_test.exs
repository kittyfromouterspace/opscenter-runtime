defmodule OpsCenter.Xmpp.JIDTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Xmpp.JID

  describe "parse/1" do
    test "full JID" do
      assert {:ok, %JID{local: "agent-7", domain: "chat.example.org", resource: "loop"}} =
               JID.parse("agent-7@chat.example.org/loop")
    end

    test "bare JID" do
      assert {:ok, %JID{local: "ops-center", domain: "chat.example.org", resource: nil}} =
               JID.parse("ops-center@chat.example.org")
    end

    test "domain-only JID" do
      assert {:ok, %JID{local: nil, domain: "chat.example.org", resource: nil}} =
               JID.parse("chat.example.org")
    end

    test "resource may contain a slash" do
      assert {:ok, %JID{local: "a", domain: "d", resource: "x/y"}} = JID.parse("a@d/x/y")
    end

    test "rejects empty / invalid" do
      assert {:error, :invalid} = JID.parse("")
      assert {:error, :invalid} = "@nolocaldomain" |> String.replace("nolocaldomain", "") |> JID.parse()
      assert {:error, :invalid} = JID.parse(123)
    end
  end

  test "bare/1 and to_string/1 round-trip" do
    jid = JID.parse!("agent-7@chat.example.org/loop")
    assert JID.bare(jid) == "agent-7@chat.example.org"
    assert JID.to_string(jid) == "agent-7@chat.example.org/loop"
    assert JID.to_string(JID.parse!("a@d")) == "a@d"
  end

  test "parse!/1 raises on bad input" do
    assert_raise ArgumentError, fn -> JID.parse!("") end
  end
end
