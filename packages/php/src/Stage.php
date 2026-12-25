<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * B-26: what OPS_CENTER_STAGE means for a page or a mail.
 *
 * Ops Center sets OPS_CENTER_STAGE to `production` for a live or platform
 * project and `test` otherwise. Anything but `production`, unset included,
 * counts as test: a forgotten setting then shows a banner on a real site,
 * which someone notices at once, instead of a test site passing for the
 * real one.
 *
 * On a test site every HTML page gets a banner right after `<body ...>` and
 * `[TEST] ` before its title, and every mail subject gets `[TEST] `.
 * Laravel: automatic through RuntimeServiceProvider. Plain PHP: call
 * Stage::startOutputBuffer() first thing in the front controller and pass
 * subjects through Stage::subject().
 *
 * The banner says `TEST`, or `TEST: dati non reali / not real data` once the
 * operator sets OPS_CENTER_TEST_DATA=masked after an anonymised copy has
 * replaced the data. Everything is idempotent and a no-op in production.
 */
final class Stage
{
    private const BANNER_ID = 'opscenter-stage-banner';
    private const PREFIX = '[TEST] ';
    private const STYLE = 'position:sticky;top:0;left:0;right:0;z-index:2147483647;margin:0;'
        . 'padding:6px 12px;background:#9b111e;color:#fff;'
        . 'font:700 14px/1.4 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;'
        . 'text-align:center;letter-spacing:.04em;text-transform:none';

    public static function isTest(): bool
    {
        return getenv('OPS_CENTER_STAGE') !== 'production';
    }

    public static function bannerText(): string
    {
        return getenv('OPS_CENTER_TEST_DATA') === 'masked'
            ? 'TEST: dati non reali / not real data'
            : 'TEST';
    }

    public static function bannerHtml(): string
    {
        return '<div id="' . self::BANNER_ID . '" role="status" style="' . self::STYLE . '">'
            . self::bannerText() . '</div>';
    }

    /** Banner after `<body ...>` and `[TEST] ` in the title; unchanged in production or without `<body`. */
    public static function inject(string $html): string
    {
        if (!self::isTest() || str_contains($html, 'id="' . self::BANNER_ID . '"')
            || preg_match('/<body\b/i', $html) !== 1) {
            return $html;
        }

        $banner = self::bannerHtml();
        $html = (string) preg_replace_callback(
            '/<body\b[^>]*>/i',
            static fn (array $m): string => $m[0] . $banner,
            $html,
            1
        );

        return (string) preg_replace('/(<title\b[^>]*>)(?!\[TEST\] )/i', '$1' . self::PREFIX, $html, 1);
    }

    public static function subject(string $subject): string
    {
        return self::isTest() && !str_starts_with($subject, self::PREFIX) ? self::PREFIX . $subject : $subject;
    }

    /**
     * Rewrite a complete HTML response in place (a Symfony/Laravel Response,
     * or anything with headers->get(), getContent() and setContent()).
     * Non-HTML, encoded and streamed responses are left alone.
     */
    public static function rewriteResponse(object $response): void
    {
        if (!self::isTest() || !isset($response->headers) || !method_exists($response, 'getContent')
            || !method_exists($response, 'setContent')) {
            return;
        }

        $type = (string) ($response->headers->get('Content-Type') ?? '');
        if (!str_starts_with(strtolower($type), 'text/html') || $response->headers->get('Content-Encoding')) {
            return;
        }

        $content = $response->getContent();
        if (!is_string($content) || $content === '') {
            return;
        }
        $injected = self::inject($content);
        if ($injected === $content) {
            return;
        }
        // Laravel's setContent() overwrites the public $original (the View that
        // view data and tests read); keep it.
        $keep = property_exists($response, 'original');
        $original = $keep ? $response->original : null;
        $response->setContent($injected);
        if ($keep) {
            $response->original = $original;
        }
    }

    /** Plain PHP: inject the banner into the page this request prints. */
    public static function startOutputBuffer(): void
    {
        if (self::isTest()) {
            ob_start([self::class, 'bufferCallback']);
        }
    }

    /** @internal the output-buffer callback; only HTML (PHP's default type) is touched */
    public static function bufferCallback(string $buffer): string
    {
        foreach (headers_list() as $header) {
            $h = strtolower($header);
            if (str_starts_with($h, 'content-encoding:')
                || (str_starts_with($h, 'content-type:') && !str_contains($h, 'text/html'))) {
                return $buffer;
            }
        }

        return self::inject($buffer);
    }
}
