defmodule OpsCenter.Xmpp.ReplyTest do
  use ExUnit.Case, async: true

  alias OpsCenter.Xmpp.Reply

  # Build a parsed inbound `<message>` element ({name, attrs, children}) the way
  # OpsCenter.Xmpp.Parser would hand it to the session.
  defp message(children), do: {"message", %{"from" => "human@chat.example.org/phone", "type" => "chat"}, children}
  defp body(text), do: {"body", %{}, [text]}
  defp thread(tok), do: {"thread", %{}, [tok]}
  defp reply(id), do: {"reply", %{"xmlns" => "urn:xmpp:reply:0", "id" => id}, []}

  describe "body/1" do
    test "extracts the message body text" do
      assert Reply.body(message([body("approve please")])) == "approve please"
    end

    test "nil when there is no body" do
      assert Reply.body(message([thread("ask-1")])) == nil
      assert Reply.body({"presence", %{}, []}) == nil
    end
  end

  describe "tokens/1" do
    test "reads the <thread> token" do
      assert Reply.tokens(message([body("yes"), thread("ask-abc")])) == ["ask-abc"]
    end

    test "reads an XEP-0461 <reply id/> token, most-specific first" do
      msg = message([reply("ask-xyz"), body("no"), thread("ask-abc")])
      assert Reply.tokens(msg) == ["ask-xyz", "ask-abc"]
    end

    test "empty when nothing correlates" do
      assert Reply.tokens(message([body("hi")])) == []
      assert Reply.tokens({"presence", %{}, []}) == []
    end
  end

  describe "parse_permission/1" do
    test "affirmative forms" do
      for t <- ["approve", "Approved", "yes", "y", "ok", "okay", "1", "yes please", "approve!", "👍"] do
        assert Reply.parse_permission(t) == :approved, "expected #{inspect(t)} -> :approved"
      end
    end

    test "negative forms" do
      for t <- ["deny", "Denied", "no", "n", "nope", "2", "no thanks", "reject.", "👎"] do
        assert Reply.parse_permission(t) == :denied, "expected #{inspect(t)} -> :denied"
      end
    end

    test "unrecognised text is :unknown" do
      for t <- ["maybe later", "what do you mean", "", "   ", nil] do
        assert Reply.parse_permission(t) == :unknown
      end
    end
  end
end
