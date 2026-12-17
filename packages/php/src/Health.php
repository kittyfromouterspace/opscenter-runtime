<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Framework-agnostic liveness response. Deliberately DB-free:
 * liveness ≠ readiness (a DB blip must not flap the health gate
 * during the migrate-once window; the swap gate has its own
 * heartbeat-truth signal for that).
 */
final class Health
{
    /**
     * @return array{0:int,1:array<string,mixed>} [http status, body]
     */
    public static function handle(): array
    {
        return [200, [
            'status' => 'ok',
            'project' => getenv('HEARTBEAT_PROJECT_SLUG') ?: null,
            'server' => getenv('SERVER_NAME') ?: gethostname(),
        ]];
    }
}
