defmodule OpsCenter.Runtime.Analytics.Bots do
  @moduledoc """
  Is this user agent a bot? (B-3242.) A deliberately small pattern list,
  harvested from `who_there`'s BotDetector: crawlers, link previewers, uptime
  monitors, HTTP libraries and headless browsers. A missing user agent counts
  as a bot, because every real browser sends one.
  """

  @pattern ~r/bot|crawl|spider|slurp|scrap|fetch|preview|monitor|uptime|pingdom|lighthouse|headless|phantom|puppeteer|playwright|selenium|curl|wget|httpie|python|java\/|go-http|okhttp|axios|node-fetch|undici|libwww|ruby|perl|php|feed|rss|facebookexternalhit|embedly|whatsapp|telegram|discord|slack|skype|bingpreview|mediapartners|ahrefs|semrush|mj12|dotbot|petal|yandex|baidu|bytespider|gptbot|claude|anthropic|perplexity|ccbot/i

  @spec bot?(String.t() | nil) :: boolean()
  def bot?(nil), do: true
  def bot?(""), do: true
  def bot?(ua) when is_binary(ua), do: Regex.match?(@pattern, ua)
  def bot?(_), do: true
end
