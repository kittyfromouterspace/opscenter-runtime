defmodule OpsCenter.Xmpp.Handler do
  @moduledoc """
  Behaviour a host app implements to react to inbound XMPP events — epic B-513,
  WA (B-531).

  The `OpsCenter.Xmpp.Session` owning the socket invokes these callbacks (in the
  session's process) as events arrive. Keep them cheap and non-blocking: offload
  real work to another process. In particular the request/reply correlation for
  `OpsCenter.Xmpp.Client.ask/4` (WC / B-533) is layered *on top* of `handle_stanza/2`,
  so a handler that wires `ask` must forward message stanzas it doesn't own.

  All callbacks except `handle_stanza/2` are optional.
  """

  @type element :: OpsCenter.Xmpp.Parser.element()

  @doc "A complete inbound stanza (`{name, attrs, children}`)."
  @callback handle_stanza(element, context :: term()) :: :ok

  @doc "The session finished binding and is established as `jid`."
  @callback handle_connected(jid :: String.t(), context :: term()) :: :ok

  @doc "The session lost its connection; `reason` is the cause."
  @callback handle_disconnected(reason :: term(), context :: term()) :: :ok

  @optional_callbacks handle_connected: 2, handle_disconnected: 2
end
