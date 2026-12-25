<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Where application logs go when VICTORIALOGS_URL is unset (and the
 * fallback when a JSON POST fails, see VictoriaLogs): UDP syslog to the
 * host's rsyslog, which forwards to VictoriaLogs. Same rules as the Elixir
 * OpsCenter.Runtime.SyslogLogger:
 *
 *   host      SYSLOG_HOST, else the default route gateway, else 127.0.0.1
 *   port      SYSLOG_PORT, else 514
 *   app name  OPSCENTER_APP_NAME, else HEARTBEAT_PROJECT_SLUG, else "php"
 *   format    RFC 3164, facility local0, fire and forget
 *
 * The guest VM runs no syslog daemon, so Laravel's own `syslog` channel
 * (local syslog) loses every line; use the `opscenter` channel instead.
 */
final class Syslog
{
    public const DEFAULT_PORT = 514;

    public static function host(string $routeTable = '/proc/net/route'): string
    {
        $env = self::env('SYSLOG_HOST');
        if ($env !== null) {
            return $env;
        }

        $routes = @file_get_contents($routeTable);
        if (is_string($routes)) {
            $gateway = self::gatewayFromRouteTable($routes);
            if ($gateway !== null) {
                return $gateway;
            }
        }

        return '127.0.0.1';
    }

    public static function port(): int
    {
        $env = self::env('SYSLOG_PORT');

        return ($env !== null && ctype_digit($env)) ? (int) $env : self::DEFAULT_PORT;
    }

    public static function appName(): string
    {
        return self::env('OPSCENTER_APP_NAME') ?? self::env('HEARTBEAT_PROJECT_SLUG') ?? 'php';
    }

    /**
     * The default route's gateway from a /proc/net/route table (hex,
     * little-endian), or null when there is none.
     */
    public static function gatewayFromRouteTable(string $table): ?string
    {
        foreach (preg_split('/\R/', $table) ?: [] as $line) {
            $cols = preg_split('/\s+/', trim($line)) ?: [];
            if (count($cols) < 3 || $cols[1] !== '00000000' || !ctype_xdigit($cols[2]) || strlen($cols[2]) !== 8) {
                continue;
            }
            $octets = array_reverse(str_split($cols[2], 2));
            $ip = implode('.', array_map('hexdec', $octets));
            if ($ip !== '0.0.0.0') {
                return $ip;
            }
        }

        return null;
    }

    /**
     * A Laravel `logging.channels.*` entry (driver monolog) that ships to
     * the host. Values are read now, from the process environment, so a
     * cached config (config:cache) does not freeze them.
     *
     * @return array<string, mixed>
     */
    public static function laravelChannel(string $routeTable = '/proc/net/route'): array
    {
        // B-62: JSON lines with `service` when VICTORIALOGS_URL is usable,
        // the UDP syslog below as the fallback for a failed POST.
        $url = VictoriaLogs::ingestUrl();
        if ($url !== null) {
            $host = VictoriaLogs::host();

            return [
                'driver' => 'monolog',
                'handler' => 'OpsCenter\Runtime\Monolog\VictoriaLogsHandler',
                'handler_with' => [
                    'url' => $url,
                    'service' => VictoriaLogs::service(),
                    'component' => VictoriaLogs::component(),
                    'host' => $host,
                    'artifactHash' => VictoriaLogs::artifactHash($host),
                    'fallbackHost' => self::host($routeTable),
                    'fallbackPort' => self::port(),
                    'ident' => self::appName(),
                    'environment' => VictoriaLogs::environment(),
                    'envPair' => VictoriaLogs::envPair(),
                ],
                // Keep the handler's formatter (level and time are fields).
                'formatter' => 'default',
                'level' => self::env('LOG_LEVEL') ?? 'info',
            ];
        }

        return [
            'driver' => 'monolog',
            'handler' => 'OpsCenter\Runtime\Monolog\UdpSyslogHandler',
            'handler_with' => [
                'host' => self::host($routeTable),
                'port' => self::port(),
                'facility' => LOG_LOCAL0,
                'ident' => self::appName(),
            ],
            'level' => self::env('LOG_LEVEL') ?? 'info',
        ];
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
