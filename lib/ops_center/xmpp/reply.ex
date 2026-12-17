defmodule OpsCenter.Xmpp.Reply do
  @moduledoc """
  Pure inbound-reply parsing for the request/reply helper — epic B-513, WC (B-533).

  `OpsCenter.Xmpp.Client.ask/4` sends a question stamped with a correlation token (a
  stanza `id`, an XEP-0359 `origin-id`, and a `<thread>` — all set to the same
  token). When a human answers, this module pulls the correlation token(s) and the
  human-typed body back out of the inbound `<message>` so `OpsCenter.Xmpp.Waiters` can
  find the blocked caller, and turns a permission reply's text into a decision.

  It is deliberately pure — no process, no socket, no ETS — so the two fiddly
  bits (which fields correlate a reply, and how loose the yes/no parse is) are
  unit-testable without a live bus.

  ## What correlates a reply

  Stock phone clients (Conversations/Monal) do **not** echo our `origin-id` back,
  and a 1:1 reply often drops the `<thread>` too, so we accept every signal we can
  and let the caller's registry decide which one hits a live waiter:

    * `<thread>` text — preserved by clients that thread a conversation.
    * XEP-0461 `<reply id="…"/>` — an explicit "in reply to" pointing at our
      original stanza `id`.

  The bare-sender fallback (resolve by who answered when only one ask is pending
  to that peer) is a registry concern, not a parse concern, so it lives in
  `OpsCenter.Xmpp.Waiters`, not here.
  """

  alias OpsCenter.Xmpp.Parser

  @type element :: Parser.element()

  # XEP-0461 message reply. Namespaces are literal in `OpsCenter.Xmpp.Parser`, so we
  # match the local element name and read its `id` attribute.
  @reply_local "reply"

  # Obvious human forms for a permission answer. Matched against the first word of
  # the reply (case-folded, punctuation stripped), so "yes please", "approve!" and
  # a bare "1" all land.
  @approve ~w(approve approved approves yes yep yeah y ok okay k ack accept accepted allow go 1 👍 ✅)
  @deny ~w(deny denied denies no nope nah n nak reject rejected decline declined stop abort 2 👎 ❌)

  @doc "The human-typed `<body>` text of an inbound message, or `nil` if it has none."
  @spec body(element()) :: String.t() | nil
  def body({"message", _attrs, children}) do
    case find_child(children, "body") do
      {_name, _attrs, texts} ->
        texts |> Enum.filter(&is_binary/1) |> Enum.join() |> nil_if_empty()

      _ ->
        nil
    end
  end

  def body(_), do: nil

  @doc """
  Candidate correlation tokens carried by an inbound message, most-specific first.
  Empty for anything that isn't a message or carries no correlating field.
  """
  @spec tokens(element()) :: [String.t()]
  def tokens({"message", _attrs, children}) do
    [reply_id(children), thread(children)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def tokens(_), do: []

  @doc """
  Classify a permission reply. Accepts obvious affirmative/negative forms;
  anything unrecognised is `:unknown` (the caller then surfaces the raw text).

      iex> OpsCenter.Xmpp.Reply.parse_permission("yes please")
      :approved
      iex> OpsCenter.Xmpp.Reply.parse_permission("2")
      :denied
      iex> OpsCenter.Xmpp.Reply.parse_permission("maybe later")
      :unknown
  """
  @spec parse_permission(String.t() | nil) :: :approved | :denied | :unknown
  def parse_permission(text) when is_binary(text) do
    word = text |> first_word() |> String.downcase() |> strip_punctuation()

    cond do
      word == "" -> :unknown
      word in @approve -> :approved
      word in @deny -> :denied
      true -> :unknown
    end
  end

  def parse_permission(_), do: :unknown

  # --- helpers ---------------------------------------------------------------

  defp thread(children) do
    case find_child(children, "thread") do
      {_name, _attrs, texts} ->
        texts |> Enum.filter(&is_binary/1) |> Enum.join() |> String.trim() |> nil_if_empty()

      _ ->
        nil
    end
  end

  defp reply_id(children) do
    case find_child(children, @reply_local) do
      {_name, attrs, _} -> attrs |> Map.get("id") |> nil_if_empty()
      _ -> nil
    end
  end

  defp find_child(children, local) do
    Enum.find(children, fn
      {name, _attrs, _kids} -> strip_ns(name) == local
      _ -> false
    end)
  end

  defp strip_ns(name) do
    case String.split(name, ":", parts: 2) do
      [_prefix, local] -> local
      [local] -> local
    end
  end

  defp first_word(text) do
    text
    |> String.trim()
    |> String.split(~r/\s+/, parts: 2)
    |> List.first()
    |> Kernel.||("")
  end

  # Keep letters/digits and the yes/no emoji; drop trailing "!" "." "," etc.
  defp strip_punctuation(word), do: String.replace(word, ~r/[^\p{L}\p{N}👍👎✅❌]/u, "")

  defp nil_if_empty(nil), do: nil
  defp nil_if_empty(""), do: nil
  defp nil_if_empty(s), do: s
end
