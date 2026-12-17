<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * One heartbeat POST — parity with the Elixir HeartbeatSender payload:
 * project_slug/server_name/vm_name/placement_name/health always;
 * migrations_pending when a probe is registered; draining always,
 * drain_safe only while draining; liveness extras merged last.
 * observed_version/config_hash are deliberately NOT sent (the host
 * pump owns them), cluster_peers is BEAM-only and omitted.
 *
 * Send once per call — looping is the caller's supervisor's job
 * (artisan command under the guest shim, or a scheduler entry).
 * Unset endpoint/token → silent no-op false (dev/test).
 */
final class Heartbeat
{
    private HttpTransport $transport;

    public function __construct(?HttpTransport $transport = null)
    {
        $this->transport = $transport ?? new StreamTransport();
    }

    /** @return bool true when the control plane accepted (2xx) */
    public function sendOnce(): bool
    {
        $endpoint = getenv('HEARTBEAT_ENDPOINT') ?: null;
        $token = getenv('HEARTBEAT_TOKEN') ?: null;

        if (!$endpoint || !$token) {
            return false;
        }

        $payload = $this->buildPayload();

        try {
            [$status] = $this->transport->post(
                $endpoint,
                [
                    'Authorization' => 'Bearer ' . $token,
                    'Content-Type' => 'application/json',
                ],
                json_encode($payload, JSON_THROW_ON_ERROR)
            );

            return $status >= 200 && $status < 300;
        } catch (\Throwable) {
            return false;
        }
    }

    /** @return array<string,mixed> */
    public function buildPayload(): array
    {
        $draining = Runtime::isDraining();

        $payload = [
            'project_slug' => getenv('HEARTBEAT_PROJECT_SLUG') ?: null,
            'server_name' => getenv('SERVER_NAME') ?: gethostname(),
            'vm_name' => getenv('VM_NAME') ?: gethostname(),
            'placement_name' => getenv('PLACEMENT_NAME') ?: 'default',
            'health' => 'ok',
            'draining' => $draining,
        ];

        $pending = Runtime::migrationsPending();
        if ($pending !== null) {
            $payload['migrations_pending'] = $pending;
        }

        if ($draining) {
            $payload['drain_safe'] = Runtime::drainSafe() ?? false;
        }

        return array_merge($payload, Runtime::livenessExtra());
    }
}
