<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Cron check-ins (OpsCenter cron kind C): an app that schedules its own jobs
 * reports each run to POST <base>/crons/<name>/checkin with
 * {status: start|success|fail, duration_ms?, error?}.
 *
 * Endpoint: CRON_CHECKIN_ENDPOINT (a base ending in /crons), else derived from
 * HEARTBEAT_ENDPOINT (/heartbeat → /crons). Token: HEARTBEAT_TOKEN (the
 * runtime capability grant). Never throws and never fails the job.
 *
 * Only the status, a duration and an error *class* name are sent, never an
 * exception message or job output: those can hold personal data.
 *
 * Laravel scheduler:
 *
 *     $checkin = new CronCheckin();
 *     $checkin->hooks($schedule->command('export:nightly')->dailyAt('03:00'), 'nightly-export');
 */
final class CronCheckin
{
    private const STATUSES = ['start', 'success', 'fail'];

    private HttpTransport $transport;

    /** @var array<string, float> start time per event name, so overlapping events keep their own */
    private array $startedAt = [];

    public function __construct(?HttpTransport $transport = null)
    {
        $this->transport = $transport ?? new StreamTransport();
    }

    public static function url(string $name): ?string
    {
        $base = getenv('CRON_CHECKIN_ENDPOINT') ?: null;
        if (!$base) {
            $heartbeat = getenv('HEARTBEAT_ENDPOINT') ?: null;
            if (!$heartbeat || !str_ends_with($heartbeat, '/heartbeat')) {
                return null;
            }
            $base = substr($heartbeat, 0, -strlen('/heartbeat')) . '/crons';
        }

        return rtrim($base, '/') . '/' . rawurlencode($name) . '/checkin';
    }

    public static function errorClass(\Throwable|string|null $error): ?string
    {
        if ($error === null) {
            return null;
        }
        $name = is_string($error) ? $error : (new \ReflectionClass($error))->getShortName();

        return preg_match('/\A[A-Za-z0-9_.:-]{1,64}\z/', $name) === 1 ? $name : null;
    }

    public function ping(string $name, string $status, ?int $durationMs = null, \Throwable|string|null $error = null): bool
    {
        $url = self::url($name);
        $token = getenv('HEARTBEAT_TOKEN') ?: null;
        if (!$url || !$token || !in_array($status, self::STATUSES, true)) {
            return false;
        }

        $body = ['status' => $status];
        if ($durationMs !== null && $durationMs >= 0) {
            $body['duration_ms'] = $durationMs;
        }
        $class = self::errorClass($error);
        if ($class !== null) {
            $body['error'] = $class;
        }

        try {
            [$code] = $this->transport->post(
                $url,
                ['Authorization' => 'Bearer ' . $token, 'Content-Type' => 'application/json'],
                json_encode($body, JSON_THROW_ON_ERROR)
            );

            return $code >= 200 && $code < 300;
        } catch (\Throwable) {
            return false;
        }
    }

    /** Runs $job between start and success/fail; rethrows the job's exception. */
    public function wrap(string $name, callable $job): mixed
    {
        $this->ping($name, 'start');
        $started = microtime(true);
        try {
            $result = $job();
        } catch (\Throwable $e) {
            $this->ping($name, 'fail', self::elapsedMs($started), $e);
            throw $e;
        }
        $this->ping($name, 'success', self::elapsedMs($started));

        return $result;
    }

    /**
     * Wires a Laravel scheduler event (anything with before/onSuccess/onFailure)
     * to start/success/fail check-ins. Returns the event for chaining.
     */
    public function hooks(object $event, string $name): object
    {
        $event->before(function () use ($name): void {
            $this->startedAt[$name] = microtime(true);
            $this->ping($name, 'start');
        });
        $event->onSuccess(function () use ($name): void {
            $this->ping($name, 'success', $this->elapsedFor($name));
        });
        $event->onFailure(function () use ($name): void {
            $this->ping($name, 'fail', $this->elapsedFor($name));
        });

        return $event;
    }

    private function elapsedFor(string $name): ?int
    {
        $started = $this->startedAt[$name] ?? null;
        unset($this->startedAt[$name]);

        return $started === null ? null : self::elapsedMs($started);
    }

    private static function elapsedMs(float $started): int
    {
        return (int) round((microtime(true) - $started) * 1000);
    }
}
