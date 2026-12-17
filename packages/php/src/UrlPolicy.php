<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Where may a bearer credential be sent? Same rule as the Elixir
 * OpsCenter.Runtime.HTTP and the Python transport:
 *
 *  - https: always (the transport verifies the certificate);
 *  - http: only to loopback, private-range IP literals (RFC 1918,
 *    fc00::/7, link-local) or hosts listed in OPSCENTER_PLAIN_HTTP_HOSTS
 *    (comma-separated). A plain-http hostname is refused by default.
 */
final class UrlPolicy
{
    public static function allowed(string $url): bool
    {
        $parts = parse_url($url);
        if ($parts === false || empty($parts['scheme']) || empty($parts['host'])) {
            return false;
        }

        $scheme = strtolower($parts['scheme']);
        $host = trim($parts['host'], '[]');

        if ($scheme === 'https') {
            return true;
        }
        if ($scheme !== 'http') {
            return false;
        }
        if ($host === 'localhost' || in_array($host, self::allowlist(), true)) {
            return true;
        }

        return self::privateIp($host);
    }

    public static function assertAllowed(string $url): void
    {
        if (!self::allowed($url)) {
            throw new \RuntimeException(
                "refusing to send credentials to {$url}: use https, or list the host in OPSCENTER_PLAIN_HTTP_HOSTS"
            );
        }
    }

    /** @return list<string> */
    private static function allowlist(): array
    {
        $raw = getenv('OPSCENTER_PLAIN_HTTP_HOSTS');
        if (!is_string($raw) || $raw === '') {
            return [];
        }

        return array_values(array_filter(array_map('trim', explode(',', $raw)), fn ($h) => $h !== ''));
    }

    private static function privateIp(string $host): bool
    {
        if (filter_var($host, FILTER_VALIDATE_IP, FILTER_FLAG_IPV4)) {
            $long = ip2long($host);
            foreach ([['127.0.0.0', 8], ['10.0.0.0', 8], ['172.16.0.0', 12], ['192.168.0.0', 16], ['169.254.0.0', 16]] as [$net, $bits]) {
                $mask = -1 << (32 - $bits);
                if (($long & $mask) === (ip2long($net) & $mask)) {
                    return true;
                }
            }

            return false;
        }

        if (filter_var($host, FILTER_VALIDATE_IP, FILTER_FLAG_IPV6)) {
            $bin = inet_pton($host);
            if ($bin === inet_pton('::1')) {
                return true;
            }
            $first = (ord($bin[0]) << 8) | ord($bin[1]);

            return ($first & 0xFE00) === 0xFC00 || ($first & 0xFFC0) === 0xFE80;
        }

        return false;
    }
}
