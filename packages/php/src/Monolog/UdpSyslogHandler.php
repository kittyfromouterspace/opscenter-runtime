<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Monolog;

use Monolog\Handler\AbstractSyslogHandler;
use Monolog\Level;
use Monolog\LogRecord;

/**
 * RFC 3164 syslog over UDP, one datagram per record, fire and forget.
 *
 * Monolog's own SyslogUdpHandler needs ext-sockets; this one uses PHP
 * streams, which every PHP build has. Same wire format as the Elixir
 * OpsCenter.Runtime.SyslogLogger: `<pri>Mmm dd hh:mm:ss host app[pid]: msg`.
 */
final class UdpSyslogHandler extends AbstractSyslogHandler
{
    /** rsyslog's default maximum message size. */
    public const MAX_BYTES = 8000;

    /** @var resource|null */
    private $socket = null;

    public function __construct(
        private readonly string $host,
        private readonly int $port = 514,
        string|int $facility = LOG_LOCAL0,
        int|string|Level $level = Level::Debug,
        bool $bubble = true,
        private readonly string $ident = 'php',
    ) {
        parent::__construct($facility, $level, $bubble);
    }

    protected function write(LogRecord $record): void
    {
        $priority = $this->facility + $this->toSyslogPriority($record->level);
        $message = rtrim((string) $record->formatted, "\r\n");
        $line = sprintf(
            '<%d>%s %s %s[%d]: %s',
            $priority,
            self::bsdTimestamp(time()),
            gethostname() ?: '-',
            $this->ident,
            getmypid() ?: 0,
            $message
        );

        $socket = $this->socket();
        if ($socket !== null) {
            @fwrite($socket, substr($line, 0, self::MAX_BYTES));
        }
    }

    public function close(): void
    {
        if (is_resource($this->socket)) {
            fclose($this->socket);
        }
        $this->socket = null;
        parent::close();
    }

    public static function bsdTimestamp(int $time): string
    {
        return gmdate('M', $time) . ' ' . str_pad(gmdate('j', $time), 2, ' ', STR_PAD_LEFT) . gmdate(' H:i:s', $time);
    }

    /** @return resource|null */
    private function socket()
    {
        if (!is_resource($this->socket)) {
            $s = @stream_socket_client("udp://{$this->host}:{$this->port}", $errno, $errstr, 1);
            $this->socket = $s === false ? null : $s;
        }

        return $this->socket;
    }
}
