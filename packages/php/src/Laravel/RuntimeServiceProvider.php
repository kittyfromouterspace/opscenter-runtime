<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Laravel;

use Illuminate\Support\Facades\Queue;
use Illuminate\Support\ServiceProvider;
use OpsCenter\Runtime\Bootstrap;
use OpsCenter\Runtime\Health;
use OpsCenter\Runtime\Runtime;
use OpsCenter\Runtime\Stage;
use OpsCenter\Runtime\Syslog;

/**
 * Laravel integration.
 *
 * Primary bootstrap hook remains `Bootstrap::run()` as the first line
 * of bootstrap/app.php (before config loading). This provider is the
 * safety net + the framework wiring:
 *   - idempotent Bootstrap::run() in register()
 *   - /health route (liveness only, DB-free)
 *   - the `opscenter` log channel: UDP syslog to the host (the platform
 *     sets LOG_CHANNEL=opscenter; the guest has no local syslog daemon)
 *   - opscenter:heartbeat / opscenter:metrics artisan commands
 *   - on a test site (OPS_CENTER_STAGE not `production`, B-26): the TEST
 *     banner and `[TEST] ` title on every HTML page, `[TEST] ` mail subjects
 *   - default probes: migrations pending (files vs migrations table),
 *     drain-safe via queue size when a draining probe isn't registered
 *
 * Register in bootstrap/providers.php:
 *   OpsCenter\Runtime\Laravel\RuntimeServiceProvider::class,
 * (or rely on package discovery via composer extra.laravel.providers).
 */
final class RuntimeServiceProvider extends ServiceProvider
{
    public function register(): void
    {
        try {
            Bootstrap::run();
        } catch (\Throwable $e) {
            // A managed app must not boot on stale secrets. Bootstrap
            // itself no-ops when inactive (local dev), so a throw here
            // means managed-but-unreachable: fail loudly, chained.
            throw new \RuntimeException(
                'OpsCenter Runtime bootstrap failed during provider registration — see Bootstrap.php',
                0,
                $e
            );
        }

        if ($this->app->bound('config')) {
            self::defineLogChannel($this->app['config']);
        }

        Runtime::registerMigrationsPending(function () {
            return $this->pendingMigrations();
        });

        if (Runtime::drainSafe() === null) {
            Runtime::registerDrainSafe(function () {
                try {
                    return Queue::size() === 0;
                } catch (\Throwable) {
                    return null;
                }
            });
        }
    }

    public function boot(): void
    {
        if ($this->app->runningInConsole()) {
            $this->commands([
                HeartbeatCommand::class,
                MetricsCommand::class,
            ]);
        }

        $healthRoute = true;
        if (function_exists('config')) {
            $healthRoute = (bool) config('opscenter.health_route', true);
        }

        self::wireStage($this->app);

        if ($healthRoute && $this->app->bound('router')) {
            $this->app['router']->get('/health', function () {
                [, $body] = Health::handle();

                return response()->json($body);
            });
        }
    }

    /**
     * B-26: on a test site, push StageBanner as global middleware and prefix
     * every outgoing mail subject. Nothing in production.
     *
     * @param \Illuminate\Contracts\Container\Container $app
     */
    public static function wireStage($app): void
    {
        if (!Stage::isTest()) {
            return;
        }

        $kernel = 'Illuminate\Contracts\Http\Kernel';
        if ($app->bound($kernel)) {
            $app->make($kernel)->pushMiddleware(StageBanner::class);
        }

        if ($app->bound('events')) {
            $app->make('events')->listen('Illuminate\Mail\Events\MessageSending', static function ($event): void {
                $message = $event->message ?? null;
                if (is_object($message) && method_exists($message, 'getSubject') && method_exists($message, 'subject')) {
                    $message->subject(Stage::subject((string) ($message->getSubject() ?? '')));
                }
            });
        }
    }

    /**
     * Define logging.channels.opscenter unless the app defines it itself.
     *
     * @param \Illuminate\Contracts\Config\Repository $config
     */
    public static function defineLogChannel($config): void
    {
        if ($config->get('logging.channels.opscenter') === null) {
            $config->set('logging.channels.opscenter', Syslog::laravelChannel());
        }
    }

    private function pendingMigrations(): ?int
    {
        try {
            $files = glob(database_path('migrations') . '/*.php') ?: [];
            $ran = \Illuminate\Support\Facades\DB::table('migrations')->count();

            return max(0, count($files) - (int) $ran);
        } catch (\Throwable) {
            return null;
        }
    }
}
