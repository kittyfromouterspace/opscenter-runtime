defmodule OpsCenter.Xmpp.SM do
  @moduledoc """
  XEP-0198 Stream Management accounting — epic B-513, WB (B-532).

  A **pure** value that tracks the two counters + the retransmit buffer the
  stream-management protocol needs, so `OpsCenter.Xmpp.Session` can stay the IO shell
  and this stays unit-testable without a socket (mirrors `Stanza`/`Parser`).

  Two counters, per XEP-0198:

    * **inbound** (`in_count`) — how many stanzas *we* have handled. When the
      server sends `<r/>` we answer `<a h=in_count/>`; when we resume we tell the
      server this count in `<resume h=…/>` so it can drop what we already have.
    * **outbound** (`out_count`) — how many stanzas *we* have sent. Each is
      buffered (with its sequence number) until the server acks it via `<a h=…/>`.
      On resume we replay everything still unacked.

  Only real stanzas (`<message>`/`<presence>`/`<iq>`) are counted — the SM nonzas
  (`<r/>`, `<a/>`, `<enable/>`, `<resume/>`) are not, so the session must route
  them past this module.
  """

  @type t :: %__MODULE__{
          enabled: boolean(),
          resume_id: String.t() | nil,
          in_count: non_neg_integer(),
          out_count: non_neg_integer(),
          unacked: [{non_neg_integer(), iodata()}]
        }

  defstruct enabled: false, resume_id: nil, in_count: 0, out_count: 0, unacked: []

  @doc "A fresh, disabled SM state (no stream management negotiated)."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Mark SM enabled after a successful `<enabled/>`. `resume_id` is the server's
  resumption id (`nil` when the server did not grant resumption — SM is still on
  for acking, just not resumable). Counters + buffer start empty: both peers count
  from zero at enable time.
  """
  @spec enable(t(), String.t() | nil) :: t()
  def enable(%__MODULE__{} = sm, resume_id) do
    %{sm | enabled: true, resume_id: resume_id, in_count: 0, out_count: 0, unacked: []}
  end

  @doc "Is SM negotiated at all (acking active)?"
  @spec enabled?(t()) :: boolean()
  def enabled?(%__MODULE__{enabled: e}), do: e

  @doc "Can we attempt `<resume/>` (SM on *and* the server granted a resume id)?"
  @spec resumable?(t()) :: boolean()
  def resumable?(%__MODULE__{enabled: e, resume_id: id}), do: e and not is_nil(id)

  @doc "The resume id the server granted, or `nil`."
  @spec resume_id(t()) :: String.t() | nil
  def resume_id(%__MODULE__{resume_id: id}), do: id

  @doc "Our inbound handled-count (the `h` we report to the server)."
  @spec in_h(t()) :: non_neg_integer()
  def in_h(%__MODULE__{in_count: n}), do: n

  @doc """
  Count one inbound stanza we handled. No-op while SM is disabled (nothing to
  account for). The session calls this for each `<message>`/`<presence>`/`<iq>`.
  """
  @spec note_inbound(t()) :: t()
  def note_inbound(%__MODULE__{enabled: false} = sm), do: sm
  def note_inbound(%__MODULE__{in_count: n} = sm), do: %{sm | in_count: n + 1}

  @doc """
  Record one outbound stanza: bump the counter and buffer its bytes for possible
  retransmit on resume. No-op while SM is disabled (the caller just writes it).
  """
  @spec track_outbound(t(), iodata()) :: t()
  def track_outbound(%__MODULE__{enabled: false} = sm, _iodata), do: sm

  def track_outbound(%__MODULE__{out_count: n, unacked: q} = sm, iodata) do
    seq = n + 1
    %{sm | out_count: seq, unacked: q ++ [{seq, iodata}]}
  end

  @doc """
  Apply a server ack `<a h=N/>`: drop every buffered stanza the server has now
  confirmed (sequence ≤ N). The buffer is kept in ascending sequence order, so
  this is a prefix drop.
  """
  @spec ack(t(), non_neg_integer()) :: t()
  def ack(%__MODULE__{unacked: q} = sm, h) do
    %{sm | unacked: Enum.drop_while(q, fn {seq, _io} -> seq <= h end)}
  end

  @doc "The still-unacked stanza bytes, oldest first — what to replay after `<resumed/>`."
  @spec pending(t()) :: [iodata()]
  def pending(%__MODULE__{unacked: q}), do: Enum.map(q, fn {_seq, io} -> io end)
end
