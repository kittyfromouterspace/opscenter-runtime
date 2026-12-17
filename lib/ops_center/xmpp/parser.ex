defmodule OpsCenter.Xmpp.Parser do
  @moduledoc """
  Incremental parser for an inbound XMPP c2s stream — epic B-513, WA (B-531).

  An XMPP stream is one long-lived XML document: the server sends
  `<?xml?><stream:stream …>` (a root element that stays **open** for the life of
  the connection), then emits each stanza as a direct child element. A DOM parse
  would never complete, so we drive `Saxy.Partial` (pure-Elixir SAX — no C NIF,
  the whole point vs `fast_xml`) and lift each *completed depth-1 element* out as
  a stanza.

  Feed bytes with `parse/2`; it returns any events that completed in that chunk:

    * `{:stream_start, name, attrs}` — the opening `<stream:stream>` header
    * `{:stanza, element}`           — one complete top-level stanza
    * `:stream_end`                  — the server closed the stream

  An `element` is `{name, attrs_map, children}` where each child is a nested
  `element` or a text binary. Namespaces are left as literal prefixed names
  (`"stream:features"`, `"message"`, …); dispatch is the caller's job.

  This module is both the wrapper struct and the `Saxy.Handler`. It holds no
  socket and does no IO — it is a pure byte→events transducer, unit-testable
  without a network.
  """

  @behaviour Saxy.Handler

  @type element :: {name :: String.t(), attrs :: %{String.t() => String.t()}, children :: [element | String.t()]}
  @type event :: {:stream_start, String.t(), map()} | {:stanza, element} | :stream_end

  @type t :: %__MODULE__{partial: Saxy.Partial.t(), next_state: map()}
  defstruct [:partial, :next_state]

  @initial %{open: 0, stack: [], emitted: []}

  @doc "A fresh parser for a new connection."
  @spec new() :: t()
  def new do
    {:ok, partial} = Saxy.Partial.new(__MODULE__, @initial)
    %__MODULE__{partial: partial, next_state: @initial}
  end

  @doc """
  Feed a chunk of received bytes. Returns `{:ok, parser, events}` with the events
  that completed in this chunk (possibly empty), or `{:error, reason}`.
  """
  @spec parse(t(), binary()) :: {:ok, t(), [event]} | {:error, term()}
  def parse(%__MODULE__{partial: partial, next_state: next_state}, data) when is_binary(data) do
    case Saxy.Partial.parse(partial, data, next_state) do
      {:cont, partial2} ->
        state = Saxy.Partial.get_state(partial2)
        events = Enum.reverse(state.emitted)
        cleared = %{state | emitted: []}
        {:ok, %__MODULE__{partial: partial2, next_state: cleared}, events}

      {:halt, _state} ->
        {:error, :stream_halted}

      {:halt, _state, _rest} ->
        {:error, :stream_halted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # --- Saxy.Handler callbacks ------------------------------------------------

  @impl true
  def handle_event(:start_document, _prolog, state), do: {:ok, state}

  @impl true
  def handle_event(:end_document, _data, state), do: {:ok, state}

  # First start_element = the stream root. Emit a header event; don't build a tree.
  def handle_event(:start_element, {name, attrs}, %{open: 0} = state) do
    {:ok, %{state | open: 1, emitted: [{:stream_start, name, Map.new(attrs)} | state.emitted]}}
  end

  # Any deeper start_element opens a stanza (or a child of one) on the stack.
  def handle_event(:start_element, {name, attrs}, state) do
    node = {name, Map.new(attrs), []}
    {:ok, %{state | open: state.open + 1, stack: [node | state.stack]}}
  end

  # Text: attach to the currently-open element; ignore whitespace under the root
  # (XMPP servers commonly send newline keepalives directly under <stream:stream>).
  def handle_event(:characters, chars, %{stack: [{n, a, ch} | rest]} = state) do
    {:ok, %{state | stack: [{n, a, [chars | ch]} | rest]}}
  end

  def handle_event(:characters, _chars, state), do: {:ok, state}

  # Stream root closing (nothing open below it).
  def handle_event(:end_element, _name, %{stack: []} = state) do
    {:ok, %{state | open: 0, emitted: [:stream_end | state.emitted]}}
  end

  # A complete top-level stanza (exactly one element on the stack).
  def handle_event(:end_element, _name, %{stack: [top]} = state) do
    {:ok, %{state | open: state.open - 1, stack: [], emitted: [{:stanza, finalize(top)} | state.emitted]}}
  end

  # A nested element closing: attach it to its parent.
  def handle_event(:end_element, _name, %{stack: [child, {pn, pa, pch} | rest]} = state) do
    parent = {pn, pa, [finalize(child) | pch]}
    {:ok, %{state | open: state.open - 1, stack: [parent | rest]}}
  end

  defp finalize({name, attrs, rev_children}), do: {name, attrs, Enum.reverse(rev_children)}
end
