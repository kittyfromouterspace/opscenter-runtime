defmodule OpsCenter.Xmpp.WaitersTest do
  # Not async: the registry is a single named public ETS table (shared state).
  use ExUnit.Case, async: false

  alias OpsCenter.Xmpp.Waiters

  # The table owner is started by OpsCenter.Runtime.Application; `ensure_table/0` is a
  # no-op if it's already up, or creates it for a `--no-start` run.
  setup do
    Waiters.ensure_table()
    :ok
  end

  test "register then resolve delivers to the waiting pid" do
    Waiters.register("ask-1", self())
    assert Waiters.waiting?("ask-1")

    assert Waiters.resolve("ask-1", "approve") == :ok
    assert_receive {:xmpp_reply, "ask-1", "approve"}
    # resolve consumes the registration
    refute Waiters.waiting?("ask-1")
  end

  test "resolve with no registered waiter is :no_waiter" do
    assert Waiters.resolve("ask-missing", "yes") == :no_waiter
  end

  test "unregister drops the waiter (later resolve is a no-op)" do
    Waiters.register("ask-2", self())
    Waiters.unregister("ask-2")
    assert Waiters.resolve("ask-2", "yes") == :no_waiter
    refute_receive {:xmpp_reply, "ask-2", _}
  end

  describe "try_deliver/1 (session-side inbound hook)" do
    defp message(children), do: {"message", %{"type" => "chat"}, children}
    defp body(text), do: {"body", %{}, [text]}
    defp thread(tok), do: {"thread", %{}, [tok]}

    test "consumes a message whose thread matches a waiter and routes the body" do
      Waiters.register("ask-3", self())
      msg = message([body("approve"), thread("ask-3")])

      assert Waiters.try_deliver(msg) == :consumed
      assert_receive {:xmpp_reply, "ask-3", "approve"}
    end

    test "passes a message that matches no waiter (handler keeps it)" do
      msg = message([body("hello"), thread("unrelated")])
      assert Waiters.try_deliver(msg) == :pass
    end

    test "passes a message with no correlation token" do
      assert Waiters.try_deliver(message([body("hi")])) == :pass
    end
  end

  describe "peer fallback (1:1 chat whose client echoed no token)" do
    defp chat(from, children), do: {"message", %{"type" => "chat", "from" => from}, children}
    defp groupchat(from, children), do: {"message", %{"type" => "groupchat", "from" => from}, children}

    test "resolves a no-token reply by bare sender when exactly one ask is pending to that peer" do
      Waiters.register("ask-p1", self(), "p1peer@chat.example.org", :chat)
      msg = chat("p1peer@chat.example.org/Conversations.xyz", [body("approve")])

      assert Waiters.try_deliver(msg) == :consumed
      assert_receive {:xmpp_reply, "ask-p1", "approve"}
      refute Waiters.waiting?("ask-p1")
    end

    test "does NOT peer-resolve when two asks are pending to the same peer (ambiguous)" do
      Waiters.register("ask-p2a", self(), "p2peer@chat.example.org", :chat)
      Waiters.register("ask-p2b", self(), "p2peer@chat.example.org", :chat)

      assert Waiters.try_deliver(chat("p2peer@chat.example.org/Phone", [body("approve")])) == :pass
      refute_receive {:xmpp_reply, _, _}
    end

    test "does not peer-resolve a groupchat message" do
      Waiters.register("ask-p3", self(), "p3peer@chat.example.org", :chat)
      assert Waiters.try_deliver(groupchat("p3peer@chat.example.org/nick", [body("approve")])) == :pass
    end

    test "does not resolve a bodyless (chat-state) message from the pending peer" do
      Waiters.register("ask-p4", self(), "p4peer@chat.example.org", :chat)
      composing = {"composing", %{"xmlns" => "http://jabber.org/protocol/chatstates"}, []}

      assert Waiters.try_deliver(chat("p4peer@chat.example.org/Phone", [composing])) == :pass
      refute_receive {:xmpp_reply, "ask-p4", _}
    end

    test "ignores a reply from a different peer" do
      Waiters.register("ask-p5", self(), "p5peer@chat.example.org", :chat)
      assert Waiters.try_deliver(chat("stranger@chat.example.org/x", [body("approve")])) == :pass
      refute_receive {:xmpp_reply, "ask-p5", _}
    end

    test "prefers an explicit thread token over the peer fallback" do
      Waiters.register("ask-p6", self(), "p6peer@chat.example.org", :chat)
      msg = chat("p6peer@chat.example.org/x", [body("approve"), thread("ask-p6")])

      assert Waiters.try_deliver(msg) == :consumed
      assert_receive {:xmpp_reply, "ask-p6", "approve"}
    end

    test "does NOT self-resolve when the token matches but the sender is not the peer" do
      Waiters.register("ask-d1", self(), "peerR@chat.example.org", :chat)
      # Our own question, as seen at a co-located recipient session: same token,
      # but `from` is the asker (or anyone) — not the peer we addressed.
      msg = chat("asker@chat.example.org/x", [body("Approve this?"), thread("ask-d1")])

      assert Waiters.try_deliver(msg) == :pass
      refute_receive {:xmpp_reply, "ask-d1", _}
    end

    test "ignores an error (bounce) message even with a matching token from the peer" do
      Waiters.register("ask-d2", self(), "peerR@chat.example.org", :chat)

      bounce =
        {"message", %{"type" => "error", "from" => "peerR@chat.example.org"}, [body("Approve this?"), thread("ask-d2")]}

      assert Waiters.try_deliver(bounce) == :pass
      refute_receive {:xmpp_reply, "ask-d2", _}
    end
  end
end
