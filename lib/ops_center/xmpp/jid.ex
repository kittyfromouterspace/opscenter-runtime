defmodule OpsCenter.Xmpp.JID do
  @moduledoc """
  A parsed XMPP address (`local@domain/resource`) — epic B-513, WA (B-531).

  All three parts are optional in the wire format, but for our use every
  connecting entity has at least `local@domain`. `resource` is assigned at bind
  time (server-generated if we don't request one) and identifies a specific
  connected session; a MUC occupant JID uses `room@service/nick`.

  We deliberately do **not** implement RFC 7622 PRECIS stringprep here (that is
  what pulls in the `stringprep` C NIF in common Elixir XMPP stacks — doc §1). Our
  JIDs are machine-generated (`agent-<id>@chat.example.org`) from a constrained
  alphabet, so byte-level handling is sufficient and NIF-free. If we ever accept
  arbitrary human-entered JIDs this assumption must be revisited.
  """

  @type t :: %__MODULE__{local: String.t() | nil, domain: String.t(), resource: String.t() | nil}

  @enforce_keys [:domain]
  defstruct [:local, :domain, :resource]

  @doc """
  Parse a bare or full JID string. Returns `{:ok, jid}` or `{:error, :invalid}`.

      iex> OpsCenter.Xmpp.JID.parse("agent-7@chat.example.org/loop")
      {:ok, %OpsCenter.Xmpp.JID{local: "agent-7", domain: "chat.example.org", resource: "loop"}}
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, :invalid}
  def parse(str) when is_binary(str) do
    {local, rest} =
      case String.split(str, "@", parts: 2) do
        [l, r] when l != "" -> {l, r}
        [r] -> {nil, r}
        _ -> {nil, ""}
      end

    {domain, resource} =
      case String.split(rest, "/", parts: 2) do
        [d, res] -> {d, res}
        [d] -> {d, nil}
      end

    if domain == "" do
      {:error, :invalid}
    else
      {:ok, %__MODULE__{local: local, domain: domain, resource: resource}}
    end
  end

  def parse(_), do: {:error, :invalid}

  @doc "Parse or raise. For known-good machine JIDs."
  @spec parse!(String.t()) :: t()
  def parse!(str) do
    case parse(str) do
      {:ok, jid} -> jid
      {:error, _} -> raise ArgumentError, "invalid JID: #{inspect(str)}"
    end
  end

  @doc "The bare JID string (`local@domain`, no resource)."
  @spec bare(t()) :: String.t()
  def bare(%__MODULE__{local: nil, domain: d}), do: d
  def bare(%__MODULE__{local: l, domain: d}), do: "#{l}@#{d}"

  @doc "The full JID string, including resource if present."
  @spec to_string(t()) :: String.t()
  def to_string(%__MODULE__{resource: nil} = jid), do: bare(jid)
  def to_string(%__MODULE__{resource: r} = jid), do: "#{bare(jid)}/#{r}"
end
