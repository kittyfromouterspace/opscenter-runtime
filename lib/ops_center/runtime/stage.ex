defmodule OpsCenter.Runtime.Stage do
  @moduledoc """
  B-26: what `OPS_CENTER_STAGE` means for a page or a mail.

  Ops Center sets `OPS_CENTER_STAGE` to `production` for a live or platform
  project and `test` otherwise. Anything but `production`, unset included,
  counts as test: a forgotten setting then shows a banner on a real site,
  which someone notices at once, instead of a test site passing for the real
  one.

  On a test site:

    * `inject/1` puts a banner right after `<body ...>` and `[TEST] ` before
      the first `<title>` text (`OpsCenter.Runtime.StagePlug` does this for
      every HTML response);
    * `subject/1` puts `[TEST] ` before a mail subject.

  The banner says `TEST`, or `TEST: dati non reali / not real data` once the
  operator sets `OPS_CENTER_TEST_DATA=masked` after an anonymised copy has
  replaced the data. Every function is idempotent and a no-op in production.
  """

  @banner_id "opscenter-stage-banner"
  @prefix "[TEST] "
  @style "position:sticky;top:0;left:0;right:0;z-index:2147483647;margin:0;" <>
           "padding:6px 12px;background:#9b111e;color:#fff;" <>
           "font:700 14px/1.4 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;" <>
           "text-align:center;letter-spacing:.04em;text-transform:none"

  @doc "Is this a test site? True unless `OPS_CENTER_STAGE` is exactly `production`."
  @spec test?() :: boolean()
  def test?, do: System.get_env("OPS_CENTER_STAGE") != "production"

  @doc "The banner's words."
  @spec banner_text() :: String.t()
  def banner_text do
    if System.get_env("OPS_CENTER_TEST_DATA") == "masked",
      do: "TEST: dati non reali / not real data",
      else: "TEST"
  end

  @doc "The banner element."
  @spec banner_html() :: String.t()
  def banner_html, do: ~s(<div id="#{@banner_id}" role="status" style="#{@style}">#{banner_text()}</div>)

  @doc "Banner after `<body ...>` and `[TEST] ` in the title; unchanged in production or without `<body`."
  @spec inject(String.t()) :: String.t()
  def inject(html) when is_binary(html) do
    if test?() and not String.contains?(html, ~s(id="#{@banner_id}")) and
         Regex.match?(~r/<body\b/i, html) do
      html
      |> then(&Regex.replace(~r/<body\b[^>]*>/i, &1, "\\0" <> banner_html(), global: false))
      |> then(&Regex.replace(~r/(<title\b[^>]*>)(?!\[TEST\] )/i, &1, "\\1" <> @prefix, global: false))
    else
      html
    end
  end

  @doc "`[TEST] ` before a mail subject on a test site, once."
  @spec subject(String.t()) :: String.t()
  def subject(subject) when is_binary(subject) do
    if test?() and not String.starts_with?(subject, @prefix), do: @prefix <> subject, else: subject
  end
end
