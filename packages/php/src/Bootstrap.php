<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Boot-time secret bundle bootstrap — same rules as the Elixir
 * OpsCenter.Runtime.Secrets and the Python package:
 *
 *  - Activation: the boot token is the switch. No readable, non-empty
 *    /run/ops/boot-token → silent no-op (null). Token but no endpoint
 *    (OPS_CENTER_URL env or /run/ops/endpoint) → no-op.
 *  - Token + endpoint → POST {url}/api/internal/secrets/bundle with the
 *    token as bearer; retry ladder 1, 3, 8, 20, 50, 120 s (≈3.5 min, rides
 *    out a control-plane swap); then the offline fallback
 *    /var/lib/ops/bundle-fallback; then RuntimeException (fail closed).
 *  - The fallback is deleted only after a successful apply; a malformed
 *    fallback is kept. A live success deletes any stale fallback unread.
 *  - The URL must pass UrlPolicy (https, or http to loopback/private
 *    addresses); otherwise nothing is sent.
 *  - Each key is applied via putenv + $_ENV + $_SERVER.
 *
 * Fetch once per container: a successful apply sets
 * OPSCENTER_RUNTIME_BOOTSTRAPPED=1. PHP shares nothing between requests, so
 * under php-fpm a call from bootstrap/app.php would otherwise fetch on every
 * request. Start php-fpm through `vendor/bin/opscenter-runtime-exec php-fpm`
 * (fetches once, exec's the server with the bundle and the marker in its
 * environment) and set `clear_env = no` in the pool so workers inherit it;
 * Bootstrap::run() then sees the marker and skips the fetch.
 *
 * Laravel: call `Bootstrap::run()` as the FIRST line of bootstrap/app.php
 * (before the Application is constructed) so config loading sees the
 * bundle. The service provider also calls it (idempotent) as a safety net.
 */
final class Bootstrap
{
    public const DEFAULT_RETRY_DELAYS = [1, 3, 8, 20, 50, 120];
    public const BOOTSTRAPPED_ENV = 'OPSCENTER_RUNTIME_BOOTSTRAPPED';

    private string $tokenPath;
    private string $endpointPath;
    private string $fallbackPath;
    private HttpTransport $transport;
    /** @var list<int> */
    private array $delays;
    /** @var \Closure(int):void */
    private \Closure $sleep;

    private static bool $ran = false;

    /**
     * @param int|list<int>|null $retry list of delays in seconds; an int is the
     *                                  pre-1.1 "attempts" knob (N attempts = first N-1 delays)
     */
    public function __construct(
        ?HttpTransport $transport = null,
        string $tokenPath = '/run/ops/boot-token',
        string $endpointPath = '/run/ops/endpoint',
        string $fallbackPath = '/var/lib/ops/bundle-fallback',
        int|array|null $retry = null,
        ?\Closure $sleep = null,
    ) {
        $this->transport = $transport ?? new StreamTransport();
        $this->tokenPath = $tokenPath;
        $this->endpointPath = $endpointPath;
        $this->fallbackPath = $fallbackPath;
        $this->delays = match (true) {
            is_array($retry) => array_values($retry),
            is_int($retry) => array_slice(self::DEFAULT_RETRY_DELAYS, 0, max($retry - 1, 0)),
            default => self::DEFAULT_RETRY_DELAYS,
        };
        $this->sleep = $sleep ?? function (int $seconds): void {
            sleep($seconds);
        };
    }

    /** Idempotent static entry point (provider + bootstrap/app.php safe). */
    public static function run(?HttpTransport $transport = null): ?array
    {
        if (self::$ran) {
            return null;
        }
        self::$ran = true;

        return (new self($transport))->apply();
    }

    /** Reset the once-guard (tests). */
    public static function reset(): void
    {
        self::$ran = false;
    }

    /**
     * @return array<string,string>|null applied bundle; [] when a parent
     *                                   process already applied it; null when inactive
     */
    public function apply(): ?array
    {
        $token = @file_get_contents($this->tokenPath);
        if ($token === false || trim($token) === '') {
            return null;
        }

        $url = $this->discoverUrl();
        if ($url === null) {
            return null;
        }

        if (getenv(self::BOOTSTRAPPED_ENV) === '1') {
            return [];
        }

        $endpoint = rtrim(trim($url), '/') . '/api/internal/secrets/bundle';
        try {
            UrlPolicy::assertAllowed($endpoint);
        } catch (\RuntimeException $e) {
            throw new \RuntimeException('OpsCenter bootstrap: ' . $e->getMessage() . ' — refusing to boot', 0, $e);
        }

        $bundle = $this->fetchBundle($endpoint, trim($token));

        if ($bundle === null) {
            $bundle = $this->readFallback();
        }

        if ($bundle === null) {
            throw new \RuntimeException(
                "OpsCenter bootstrap: bundle fetch failed and no usable fallback at {$this->fallbackPath} — refusing to boot"
            );
        }

        $this->applyEnv($bundle);
        // Live success: stale fallback goes unread. Fallback path: deleted
        // only now, after a successful apply (one-shot).
        $this->deleteFallback();
        putenv(self::BOOTSTRAPPED_ENV . '=1');
        $_ENV[self::BOOTSTRAPPED_ENV] = '1';
        $_SERVER[self::BOOTSTRAPPED_ENV] = '1';

        return $bundle;
    }

    private function discoverUrl(): ?string
    {
        $env = getenv('OPS_CENTER_URL');
        if (is_string($env) && $env !== '') {
            return $env;
        }

        $file = @file_get_contents($this->endpointPath);

        return ($file !== false && trim($file) !== '') ? trim($file) : null;
    }

    private function fetchBundle(string $endpoint, string $token): ?array
    {
        $attempts = array_merge([null], $this->delays);

        foreach ($attempts as $delay) {
            if ($delay !== null) {
                ($this->sleep)($delay);
            }

            try {
                [$status, $body] = $this->transport->post(
                    $endpoint,
                    ['Authorization' => 'Bearer ' . $token, 'Content-Type' => 'application/json'],
                    '{}'
                );

                if ($status >= 200 && $status < 300) {
                    $decoded = json_decode($body, true);
                    if (isset($decoded['bundle']) && is_array($decoded['bundle'])) {
                        return $decoded['bundle'];
                    }
                }
            } catch (\Throwable) {
                // fall through to the next attempt
            }
        }

        return null;
    }

    /** Valid, non-empty bundle or null. Never deletes: a bad file is kept. */
    private function readFallback(): ?array
    {
        $raw = @file_get_contents($this->fallbackPath);
        if ($raw === false) {
            return null;
        }

        $decoded = json_decode($raw, true);
        $bundle = is_array($decoded) ? ($decoded['bundle'] ?? null) : null;

        return (is_array($bundle) && $bundle !== []) ? $bundle : null;
    }

    private function deleteFallback(): void
    {
        if (file_exists($this->fallbackPath)) {
            @unlink($this->fallbackPath);
        }
    }

    private function applyEnv(array $bundle): void
    {
        foreach ($bundle as $key => $value) {
            $value = (string) $value;
            putenv($key . '=' . $value);
            $_ENV[$key] = $value;
            $_SERVER[$key] = $value;
        }
    }
}
