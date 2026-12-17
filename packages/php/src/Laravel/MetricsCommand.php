<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Laravel;

use Illuminate\Console\Command;
use OpsCenter\Runtime\Metrics;
use OpsCenter\Runtime\Runtime;

/**
 * `php artisan opscenter:metrics [--interval=60]`
 *
 * Pushes registered collectors (+ built-in php_memory_peak_bytes)
 * once, or loops under the guest supervisor.
 */
final class MetricsCommand extends Command
{
    protected $signature = 'opscenter:metrics {--interval=0 : loop forever, pushing every N seconds}';

    protected $description = 'Push OpsCenter metrics (schema v1) from registered collectors';

    public function handle(): int
    {
        $interval = (int) $this->option('interval');
        $metrics = new Metrics();

        do {
            $sent = $metrics->pushOnce();
            $count = count(Metrics::normalize(Runtime::collectMetrics()));
            $this->info($sent ? "metrics pushed ({$count} series)" : 'metrics skipped/failed (no endpoint/token or refused)');

            if ($interval > 0) {
                sleep($interval);
            }
        } while ($interval > 0);

        return self::SUCCESS;
    }
}
