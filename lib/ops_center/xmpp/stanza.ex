defmodule OpsCenter.Xmpp.Stanza do
  @moduledoc """
  Builders for the small set of XMPP stanzas the fleet client sends — epic
  B-513, WA (B-531).

  Send side only produces **iodata** (hand-rolled; the outbound stanza set is
  tiny and fixed, so a builder library would be dead weight). Parsing inbound
  stanzas is `OpsCenter.Xmpp.Parser`'s job. We speak a restricted profile — c2s client,
  no server/federation role — so this is deliberately not a general XMPP toolkit.

  Namespaces we use:

    * stream        `http://etherx.jabber.org/streams`
    * jabber:client `jabber:client`
    * STARTTLS      `urn:ietf:params:xml:ns:xmpp-tls`
    * SASL          `urn:ietf:params:xml:ns:xmpp-sasl`
    * bind          `urn:ietf:params:xml:ns:xmpp-bind`
    * SM (XEP-0198) `urn:xmpp:sm:3`  (WB / B-532 drives this)
    * MUC           `http://jabber.org/protocol/muc`
  """

  @ns_stream "http://etherx.jabber.org/streams"
  @ns_client "jabber:client"
  @ns_tls "urn:ietf:params:xml:ns:xmpp-tls"
  @ns_sasl "urn:ietf:params:xml:ns:xmpp-sasl"
  @ns_bind "urn:ietf:params:xml:ns:xmpp-bind"
  @ns_sm "urn:xmpp:sm:3"
  @ns_muc "http://jabber.org/protocol/muc"

  @doc "Opening `<stream:stream>` header (the root element is intentionally left open)."
  @spec stream_header(String.t()) :: iodata()
  def stream_header(domain) do
    [
      ~s(<?xml version="1.0"?>),
      ~s(<stream:stream to="),
      attr(domain),
      ~s(" xmlns="),
      @ns_client,
      ~s(" xmlns:stream="),
      @ns_stream,
      ~s(" version="1.0">)
    ]
  end

  @doc "Closing tag for the stream root."
  @spec stream_close() :: iodata()
  def stream_close, do: "</stream:stream>"

  @doc "STARTTLS command."
  @spec starttls() :: iodata()
  def starttls, do: [~s(<starttls xmlns="), @ns_tls, ~s("/>)]

  @doc """
  SASL PLAIN auth. Payload is `\\0user\\0password` base64-encoded. Only sent over
  an already-TLS-secured channel.
  """
  @spec sasl_plain(String.t(), String.t()) :: iodata()
  def sasl_plain(user, password) do
    payload = Base.encode64(<<0>> <> user <> <<0>> <> password)
    [~s(<auth xmlns="), @ns_sasl, ~s(" mechanism="PLAIN">), payload, ~s(</auth>)]
  end

  @doc "Resource-binding IQ. `resource` nil ⇒ let the server assign one."
  @spec bind_iq(String.t(), String.t() | nil) :: iodata()
  def bind_iq(id, resource \\ nil) do
    inner =
      case resource do
        nil -> []
        r -> [~s(<resource>), text(r), ~s(</resource>)]
      end

    [
      ~s(<iq type="set" id="),
      attr(id),
      ~s("><bind xmlns="),
      @ns_bind,
      ~s(">),
      inner,
      ~s(</bind></iq>)
    ]
  end

  @doc "Availability presence (optionally with a `show` state + status text)."
  @spec presence(keyword()) :: iodata()
  def presence(opts \\ []) do
    to = Keyword.get(opts, :to)
    show = Keyword.get(opts, :show)
    status = Keyword.get(opts, :status)
    type = Keyword.get(opts, :type)

    attrs =
      [
        if(to, do: [~s( to="), attr(to), ~s(")], else: []),
        if(type, do: [~s( type="), attr(to_string(type)), ~s(")], else: [])
      ]

    body =
      [
        if(show, do: [~s(<show>), text(to_string(show)), ~s(</show>)], else: []),
        if(status, do: [~s(<status>), text(status), ~s(</status>)], else: [])
      ]

    case body do
      [[], []] -> [~s(<presence), attrs, ~s(/>)]
      _ -> [~s(<presence), attrs, ~s(>), body, ~s(</presence>)]
    end
  end

  @doc "A `<message>` stanza. `type` is `:chat` (1:1) or `:groupchat` (MUC)."
  @spec message(String.t(), String.t(), keyword()) :: iodata()
  def message(to, body_text, opts \\ []) do
    type = Keyword.get(opts, :type, :chat)
    id = Keyword.get(opts, :id)
    thread = Keyword.get(opts, :thread)
    # XEP-0359 origin-id for reply correlation (WC / B-533).
    origin_id = Keyword.get(opts, :origin_id)

    id_attr = if id, do: [~s( id="), attr(id), ~s(")], else: []

    extras =
      [
        if(thread, do: [~s(<thread>), text(thread), ~s(</thread>)], else: []),
        if(origin_id,
          do: [~s(<origin-id xmlns="urn:xmpp:sid:0" id="), attr(origin_id), ~s("/>)],
          else: []
        )
      ]

    [
      ~s(<message to="),
      attr(to),
      ~s(" type="),
      attr(to_string(type)),
      ~s("),
      id_attr,
      ~s(><body>),
      text(body_text),
      ~s(</body>),
      extras,
      ~s(</message>)
    ]
  end

  @doc "MUC join: directed presence to `room/nick` carrying the MUC `<x/>`."
  @spec muc_join(String.t(), String.t()) :: iodata()
  def muc_join(room_jid, nick) do
    [
      ~s(<presence to="),
      attr("#{room_jid}/#{nick}"),
      ~s("><x xmlns="),
      @ns_muc,
      ~s("/></presence>)
    ]
  end

  # --- XEP-0198 Stream Management (fleshed out in WB / B-532) ----------------

  @doc "Enable stream management with resumption."
  @spec sm_enable() :: iodata()
  def sm_enable, do: [~s(<enable xmlns="), @ns_sm, ~s(" resume="true"/>)]

  @doc "Request an ack (`<r/>`)."
  @spec sm_request() :: iodata()
  def sm_request, do: [~s(<r xmlns="), @ns_sm, ~s("/>)]

  @doc "Answer an inbound ack request (`<a h='N'/>`)."
  @spec sm_ack(non_neg_integer()) :: iodata()
  def sm_ack(h), do: [~s(<a xmlns="), @ns_sm, ~s(" h="), Integer.to_string(h), ~s("/>)]

  @doc """
  Resume a previously-enabled stream (XEP-0198 §5). `previd` is the id the server
  returned in `<enabled/>`; `h` is the count of stanzas we have handled so far, so
  the server can drop everything it already knows we received.
  """
  @spec sm_resume(String.t(), non_neg_integer()) :: iodata()
  def sm_resume(previd, h) do
    [~s(<resume xmlns="), @ns_sm, ~s(" previd="), attr(previd), ~s(" h="), Integer.to_string(h), ~s("/>)]
  end

  # --- Escaping --------------------------------------------------------------

  @doc "Escape text content (`<`, `&`, `>`)."
  @spec text(String.t()) :: String.t()
  def text(s) when is_binary(s) do
    s
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  @doc "Escape an attribute value (text plus quotes)."
  @spec attr(String.t()) :: String.t()
  def attr(s) when is_binary(s) do
    s
    |> text()
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
