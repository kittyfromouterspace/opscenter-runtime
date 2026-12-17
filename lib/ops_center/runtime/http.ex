defmodule OpsCenter.Runtime.HTTP do
  @moduledoc """
  Transport policy for the runtime's outbound calls to the control plane
  (secret-bundle fetch, heartbeat, metrics push).

  Every one of those requests carries a bearer credential, so:

    * `https://` URLs verify the server certificate against the system CA
      store (`:public_key.cacerts_get/0`) with hostname checking. `:httpc`
      does not do this unless told to.
    * Plain `http://` is accepted only to loopback, to private-range IP
      literals (RFC 1918, RFC 4193 `fc00::/7`, link-local) — the shape of a
      host-local bridge between a guest and its host — or to hosts listed in
      `config :ops_center_runtime, :plain_http_hosts, ["name", ...]`.
      A plain-http *hostname* is refused by default: DNS can point it anywhere.
    * Redirects are never followed automatically, so a 30x cannot carry the
      bearer to another origin.
  """

  @type headers :: [{String.t(), String.t()}]

  @doc "Is `url` acceptable for a credential-bearing request?"
  @spec check_url(term()) :: :ok | {:error, {:insecure_url, term()}}
  def check_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" ->
        :ok

      %URI{scheme: "http", host: host} when is_binary(host) and host != "" ->
        if plain_http_allowed?(host), do: :ok, else: {:error, {:insecure_url, url}}

      _ ->
        {:error, {:insecure_url, url}}
    end
  end

  def check_url(url), do: {:error, {:insecure_url, url}}

  @doc """
  `:httpc` HTTP options for `url`: TLS peer verification for https, no
  automatic redirects, plus the given `:timeout` / `:connect_timeout`.
  """
  @spec http_options(String.t(), keyword()) :: keyword()
  def http_options(url, opts) do
    base =
      [autoredirect: false]
      |> put_if(:timeout, Keyword.get(opts, :timeout))
      |> put_if(:connect_timeout, Keyword.get(opts, :connect_timeout))

    case URI.parse(url) do
      %URI{scheme: "https"} -> Keyword.put(base, :ssl, ssl_options())
      _ -> base
    end
  end

  @doc """
  POST `body` to `url` after the policy check. Returns
  `{:ok, status, body_binary}` or `{:error, reason}`; an insecure URL is
  refused without any network activity.
  """
  @spec post(String.t(), headers(), iodata(), keyword()) ::
          {:ok, non_neg_integer(), binary()} | {:error, term()}
  def post(url, headers, body, opts \\ []) do
    with :ok <- check_url(url),
         :ok <- ensure_started() do
      content_type = Keyword.get(opts, :content_type, "application/json")

      request =
        {String.to_charlist(url), Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end),
         String.to_charlist(content_type), IO.iodata_to_binary(body)}

      case :httpc.request(:post, request, http_options(url, opts), body_format: :binary) do
        {:ok, {{_, status, _}, _resp_headers, resp}} -> {:ok, status, resp}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc false
  def ssl_options do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
  end

  defp plain_http_allowed?(host) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]")

    host in ["localhost"] or host in allowlist() or private_ip?(host)
  end

  defp allowlist do
    :ops_center_runtime
    |> Application.get_env(:plain_http_hosts, [])
    |> List.wrap()
  end

  defp private_ip?(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {10, _, _, _}} -> true
      {:ok, {172, b, _, _}} when b in 16..31 -> true
      {:ok, {192, 168, _, _}} -> true
      {:ok, {169, 254, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      {:ok, {a, _, _, _, _, _, _, _}} when a in 0xFC00..0xFDFF -> true
      {:ok, {a, _, _, _, _, _, _, _}} when a in 0xFE80..0xFEBF -> true
      _ -> false
    end
  end

  defp ensure_started do
    with {:ok, _} <- :application.ensure_all_started(:ssl),
         {:ok, _} <- :application.ensure_all_started(:inets) do
      :ok
    end
  end

  defp put_if(kw, _k, nil), do: kw
  defp put_if(kw, k, v), do: Keyword.put(kw, k, v)
end
