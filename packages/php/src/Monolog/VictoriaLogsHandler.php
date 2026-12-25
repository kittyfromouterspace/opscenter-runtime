<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Monolog;

use Monolog\Formatter\FormatterInterface;
use Monolog\Formatter\LineFormatter;
use Monolog\Handler\AbstractProcessingHandler;
use Monolog\Handler\HandlerInterface;
use Monolog\Level;
use Monolog\LogRecord;
use OpsCenter\Runtime\HttpTransport;
use OpsCenter\Runtime\StreamTransport;
use OpsCenter\Runtime\VictoriaLogs;

/**
 * Monolog handler that POSTs JSON lines to VictoriaLogs' `/insert/jsonline`
 * (B-62, the Elixir B-313 contract; see OpsCenter\Runtime\VictoriaLogs).
 *
 * One POST per record, one per batch for handleBatch. Short timeouts so a
 * request never waits long on logging. A failed POST (error, timeout,
 * non-2xx) hands the records to the fallback handler (the UDP syslog
 * handler when built from the `opscenter` channel). Never throws.
 */
final class VictoriaLogsHandler extends AbstractProcessingHandler
{
    private HttpTransport $transport;

    private ?HandlerInterface $fallback;

    public function __construct(
        private readonly string $url,
        private readonly string $service,
        private readonly string $component = 'app',
        private readonly ?string $host = null,
        private readonly ?string $artifactHash = null,
        ?string $fallbackHost = null,
        int $fallbackPort = 514,
        string $ident = 'php',
        int|string|Level $level = Level::Debug,
        bool $bubble = true,
        ?HttpTransport $transport = null,
        ?HandlerInterface $fallback = null,
        // B-64: the environment fields, last so positional callers keep working.
        private readonly ?string $environment = null,
        private readonly ?string $envPair = null,
    ) {
        parent::__construct($level, $bubble);
        $this->transport = $transport ?? new StreamTransport(connectTimeout: 1, timeout: 2);
        $this->fallback = $fallback
            ?? ($fallbackHost !== null ? new UdpSyslogHandler($fallbackHost, $fallbackPort, LOG_LOCAL0, $level, true, $ident) : null);
    }

    protected function write(LogRecord $record): void
    {
        $this->ship([$record]);
    }

    public function handleBatch(array $records): void
    {
        $records = array_values(array_filter($records, fn (LogRecord $r) => $this->isHandling($r)));
        if ($records === []) {
            return;
        }
        $this->ship(array_map(function (LogRecord $r): LogRecord {
            $r = $this->processRecord($r);

            return $r->with(formatted: $this->getFormatter()->format($r));
        }, $records));
    }

    /** @param list<LogRecord> $records */
    private function ship(array $records): void
    {
        $lines = [];
        foreach ($records as $record) {
            $entry = VictoriaLogs::entry(
                rtrim((string) $record->formatted, "\r\n"),
                $record->level->getName(),
                (float) $record->datetime->format('U.u'),
                $this->service,
                $this->host,
                $this->component,
                $this->artifactHash,
                $this->environment,
                $this->envPair,
            );
            $json = json_encode($entry, JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE);
            if (is_string($json)) {
                $lines[] = $json;
            }
        }
        if ($lines === []) {
            return;
        }

        $delivered = false;
        try {
            [$status] = $this->transport->post($this->url, ['Content-Type' => 'application/stream+json'], implode("\n", $lines));
            $delivered = $status >= 200 && $status < 300;
        } catch (\Throwable) {
            $delivered = false;
        }

        if (!$delivered && $this->fallback !== null) {
            foreach ($records as $record) {
                try {
                    $this->fallback->handle($record);
                } catch (\Throwable) {
                    // logging never breaks the app
                }
            }
        }
    }

    protected function getDefaultFormatter(): FormatterInterface
    {
        // level and time are fields of their own; keep the channel, message
        // and context in _msg.
        return new LineFormatter('%channel%.%level_name%: %message% %context% %extra%', null, true, true);
    }

    public function close(): void
    {
        $this->fallback?->close();
        parent::close();
    }
}
