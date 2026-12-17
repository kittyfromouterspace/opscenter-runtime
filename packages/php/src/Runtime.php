<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Static provider registry — the app registers framework-specific
 * probes once; heartbeat/metrics read them fail-soft (any throw or
 * non-int/non-bool result degrades to "unknown", never breaks the beat).
 */
final class Runtime
{
    /** @var null|callable():?int */
    private static $migrationsPending = null;

    /** @var null|callable():?bool drain-safe probe (consulted only while draining) */
    private static $drainSafe = null;

    /** @var null|callable():bool draining probe */
    private static $draining = null;

    /** @var null|callable():array liveness extra fields */
    private static $liveness = null;

    /** @var array<int, callable():array> */
    private static array $collectors = [];

    public static function registerMigrationsPending(callable $fn): void
    {
        self::$migrationsPending = $fn;
    }

    public static function registerDrainSafe(callable $fn): void
    {
        self::$drainSafe = $fn;
    }

    public static function registerDraining(callable $fn): void
    {
        self::$draining = $fn;
    }

    public static function registerLiveness(callable $fn): void
    {
        self::$liveness = $fn;
    }

    /** @param callable():array $fn returns metric rows for Metrics::push */
    public static function registerCollector(callable $fn): void
    {
        self::$collectors[] = $fn;
    }

    public static function migrationsPending(): ?int
    {
        return self::probeInt(self::$migrationsPending);
    }

    public static function isDraining(): bool
    {
        return self::probeBool(self::$draining) ?? false;
    }

    public static function drainSafe(): ?bool
    {
        return self::probeBool(self::$drainSafe);
    }

    /** @return array<string,mixed> */
    public static function livenessExtra(): array
    {
        if (self::$liveness === null) {
            return [];
        }

        try {
            $out = (self::$liveness)();

            return is_array($out) ? $out : [];
        } catch (\Throwable) {
            return [];
        }
    }

    /** @return array<int,array> */
    public static function collectMetrics(): array
    {
        $metrics = [
            ['name' => 'php_memory_peak_bytes', 'kind' => 'gauge', 'value' => memory_get_peak_usage()],
        ];

        foreach (self::$collectors as $fn) {
            try {
                $rows = $fn();
                if (is_array($rows)) {
                    $metrics = array_merge($metrics, $rows);
                }
            } catch (\Throwable) {
                // A broken collector never blocks the push of the others.
            }
        }

        return $metrics;
    }

    public static function reset(): void
    {
        self::$migrationsPending = null;
        self::$drainSafe = null;
        self::$draining = null;
        self::$liveness = null;
        self::$collectors = [];
    }

    private static function probeInt(?callable $fn): ?int
    {
        if ($fn === null) {
            return null;
        }

        try {
            $v = $fn();

            return is_int($v) ? $v : null;
        } catch (\Throwable) {
            return null;
        }
    }

    private static function probeBool(?callable $fn): ?bool
    {
        if ($fn === null) {
            return null;
        }

        try {
            $v = $fn();

            return is_bool($v) ? $v : null;
        } catch (\Throwable) {
            return null;
        }
    }
}
