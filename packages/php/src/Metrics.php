<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Metrics push — wire schema v1, identical to the Elixir
 * OpsCenter.Runtime.Metrics validate_payload/1 contract:
 * {v:1, collected_at, metrics:[{name,kind,value,labels?,unit?,scope?}]}.
 * Endpoint: METRICS_ENDPOINT env, else derived from HEARTBEAT_ENDPOINT
 * (/heartbeat → /metrics). Token: HEARTBEAT_TOKEN bearer (or
 * OPS_CENTER_METRICS_TOKEN when set). Unset → silent no-op.
 */
final class Metrics
{
    private HttpTransport $transport;

    public function __construct(?HttpTransport $transport = null)
    {
        $this->transport = $transport ?? new StreamTransport();
    }

    /**
     * Validate + normalize rows; invalid rows are dropped (the Elixir
     * pusher refuses the whole push on invalid payloads — here the
     * builder guarantees validity by dropping, which the control
     * plane's whole-push validation still backstops).
     *
     * @param array<int,mixed> $rows
     * @return array<int,array<string,mixed>>
     */
    public static function normalize(array $rows): array
    {
        $out = [];

        foreach ($rows as $row) {
            if (!is_array($row)) {
                continue;
            }

            $name = $row['name'] ?? null;
            $kind = $row['kind'] ?? null;
            $value = $row['value'] ?? null;

            if (!is_string($name) || $name === '' || !is_string($kind) || !is_numeric($value)) {
                continue;
            }

            $metric = [
                'name' => $name,
                'kind' => $kind,
                'value' => $value + 0,
            ];

            if (isset($row['labels']) && is_array($row['labels'])) {
                $metric['labels'] = array_map(fn ($v) => (string) $v, $row['labels']);
            }
            if (isset($row['unit']) && is_string($row['unit'])) {
                $metric['unit'] = $row['unit'];
            }
            if (isset($row['scope']) && is_string($row['scope'])) {
                $metric['scope'] = $row['scope'];
            }

            $out[] = $metric;
        }

        return $out;
    }

    /** @return array<string,mixed> */
    public static function payload(array $rows): array
    {
        return [
            'v' => 1,
            // gmdate('c') matches ISO-8601 UTC the Elixir side parses.
            'collected_at' => gmdate('c'),
            'metrics' => self::normalize($rows),
        ];
    }

    /** Collect registered collectors and push once. False = skipped/refused. */
    public function pushOnce(): bool
    {
        $endpoint = self::endpoint();
        $token = getenv('OPS_CENTER_METRICS_TOKEN') ?: (getenv('HEARTBEAT_TOKEN') ?: null);

        if (!$endpoint || !$token) {
            return false;
        }

        try {
            [$status] = $this->transport->post(
                $endpoint,
                [
                    'Authorization' => 'Bearer ' . $token,
                    'Content-Type' => 'application/json',
                ],
                json_encode(self::payload(Runtime::collectMetrics()), JSON_THROW_ON_ERROR)
            );

            return $status >= 200 && $status < 300;
        } catch (\Throwable) {
            return false;
        }
    }

    public static function endpoint(): ?string
    {
        $explicit = getenv('METRICS_ENDPOINT') ?: null;
        if ($explicit) {
            return $explicit;
        }

        $heartbeat = getenv('HEARTBEAT_ENDPOINT') ?: null;
        if ($heartbeat && str_ends_with($heartbeat, '/heartbeat')) {
            return substr($heartbeat, 0, -strlen('/heartbeat')) . '/metrics';
        }

        return null;
    }
}
