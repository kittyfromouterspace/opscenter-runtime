<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Laravel;

use Illuminate\Console\Command;
use OpsCenter\Runtime\Heartbeat;

/**
 * `php artisan opscenter:heartbeat [--interval=60]`
 *
 * One-shot by default (scheduler/cron friendly); loops when
 * --interval is given (the guest shim's supervisor runs it that way).
 */
final class HeartbeatCommand extends Command
{
    protected $signature = 'opscenter:heartbeat {--interval=0 : loop forever, beating every N seconds}';

    protected $description = 'POST one OpsCenter heartbeat (project slug, health, migrations pending, drain state)';

    public function handle(): int
    {
        $interval = (int) $this->option('interval');
        $heartbeat = new Heartbeat();

        do {
            $sent = $heartbeat->sendOnce();
            $this->info($sent ? 'heartbeat sent' : 'heartbeat skipped/failed (no endpoint/token or refused)');

            if ($interval > 0) {
                sleep($interval);
            }
        } while ($interval > 0);

        return self::SUCCESS;
    }
}
