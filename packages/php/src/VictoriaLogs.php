<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Application logs as JSON lines to the host's VictoriaLogs
 * (`$VICTORIALOGS_URL/insert/jsonline`), the contract of the Elixir
 * OpsCenter.Runtime.VictoriaLogsLogger (B-313):
 *
 *   _msg, _time, level, service, host, source "app", component, artifact_hash
 *
 *   service    HEARTBEAT_PROJECT_SLUG, else OPSCENTER_APP_NAME, else "php" —
 *              the project slug first, so OpsCenter files the lines under
 *              the project
 *   component  OPSCENTER_APP_NAME, else "app"
 *   host       the VM hostname (its name, `<slug>-<12 hex>`)
 *   artifact   ARTIFACT_HASH cut to 12, else the hostname's `-<12 hex>`
 *   environment / env_pair  OPS_CENTER_ENVIRONMENT (test | live) and
 *              OPS_CENTER_ENV_PAIR (the live project's slug of a linked
 *              test/live pair), set by OpsCenter (B-64); left out when unset
 *
 * Without a usable VICTORIALOGS_URL the `opscenter` channel stays on UDP
 * syslog (Syslog), which is also the fallback for a failed POST.
 */
final class VictoriaLogs
{
    public const LEVELS = ['debug', 'info', 'notice', 'warning', 'error', 'critical', 'alert', 'emergency'];

    /** `$VICTORIALOGS_URL/insert/jsonline`, or null when unset or not http(s). */
    public static function ingestUrl(): ?string
    {
        $raw = trim((string) self::env('VICTORIALOGS_URL'));
        if ($raw === '') {
            return null;
        }
        $parts = parse_url($raw);
        if ($parts === false || empty($parts['host']) || !in_array(strtolower($parts['scheme'] ?? ''), ['http', 'https'], true)) {
            return null;
        }

        return rtrim($raw, '/') . '/insert/jsonline';
    }

    public static function service(): string
    {
        return self::env('HEARTBEAT_PROJECT_SLUG') ?? self::env('OPSCENTER_APP_NAME') ?? 'php';
    }

    public static function component(): string
    {
        return self::env('OPSCENTER_APP_NAME') ?? 'app';
    }

    public static function host(): ?string
    {
        $h = gethostname();

        return is_string($h) && $h !== '' ? $h : null;
    }

    public static function artifactHash(?string $hostname): ?string
    {
        $env = self::env('ARTIFACT_HASH');
        if ($env !== null) {
            return substr($env, 0, 12);
        }

        return ($hostname !== null && preg_match('/-([0-9a-f]{12})$/', $hostname, $m) === 1) ? $m[1] : null;
    }

    /** B-64: `test` or `live`, or null when OpsCenter does not set it. */
    public static function environment(): ?string
    {
        return self::trimmed('OPS_CENTER_ENVIRONMENT');
    }

    /** B-64: the live project's slug of a linked test/live pair, or null. */
    public static function envPair(): ?string
    {
        return self::trimmed('OPS_CENTER_ENV_PAIR');
    }

    public static function level(string $name): string
    {
        $l = strtolower($name);

        return in_array($l, self::LEVELS, true) ? $l : 'info';
    }

    /**
     * One log line. Fields with no value are left out.
     *
     * @return array<string, string>
     */
    public static function entry(
        string $message,
        string $level,
        float $time,
        string $service,
        ?string $host,
        string $component,
        ?string $artifactHash,
        ?string $environment = null,
        ?string $envPair = null,
    ): array {
        $stamp = \DateTimeImmutable::createFromFormat('U.u', sprintf('%.6F', $time), new \DateTimeZone('UTC'));
        $entry = [
            '_msg' => $message,
            '_time' => $stamp === false ? gmdate('Y-m-d\TH:i:s\Z') : $stamp->format('Y-m-d\TH:i:s.u\Z'),
            'level' => self::level($level),
            'service' => $service,
            'host' => $host,
            'source' => 'app',
            'component' => $component,
            'artifact_hash' => $artifactHash,
            'environment' => $environment,
            'env_pair' => $envPair,
        ];

        return array_filter($entry, static fn ($v) => $v !== null && $v !== '');
    }

    private static function trimmed(string $key): ?string
    {
        $v = self::env($key);
        $v = $v === null ? '' : trim($v);

        return $v === '' ? null : $v;
    }

    private static function env(string $key): ?string
    {
        $v = getenv($key);
        if ($v === false || $v === '') {
            $v = $_ENV[$key] ?? $_SERVER[$key] ?? null;
        }

        return (is_string($v) && $v !== '') ? $v : null;
    }
}
