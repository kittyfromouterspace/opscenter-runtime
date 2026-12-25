<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Production transport: curl when available, PHP streams otherwise.
 * Both verify TLS peers/hostnames explicitly, never follow redirects
 * (a 30x must not carry the bearer to another origin), and refuse URLs
 * that UrlPolicy rejects.
 */
final class StreamTransport implements HttpTransport
{
    /**
     * @param int $connectTimeout seconds to connect (curl)
     * @param int $timeout        seconds for the whole request
     */
    public function __construct(
        private readonly int $connectTimeout = 2,
        private readonly int $timeout = 10,
    ) {
    }

    public function post(string $url, array $headers, string $body): array
    {
        UrlPolicy::assertAllowed($url);

        if (extension_loaded('curl')) {
            return $this->viaCurl($url, $headers, $body);
        }

        return $this->viaStreams($url, $headers, $body);
    }

    private function viaCurl(string $url, array $headers, string $body): array
    {
        $ch = curl_init($url);
        $headerLines = [];
        foreach ($headers as $k => $v) {
            $headerLines[] = $k . ': ' . $v;
        }

        curl_setopt_array($ch, [
            CURLOPT_POST => true,
            CURLOPT_POSTFIELDS => $body,
            CURLOPT_HTTPHEADER => $headerLines,
            CURLOPT_RETURNTRANSFER => true,
            CURLOPT_CONNECTTIMEOUT => $this->connectTimeout,
            CURLOPT_TIMEOUT => $this->timeout,
            CURLOPT_FOLLOWLOCATION => false,
            CURLOPT_SSL_VERIFYPEER => true,
            CURLOPT_SSL_VERIFYHOST => 2,
            CURLOPT_PROTOCOLS => CURLPROTO_HTTP | CURLPROTO_HTTPS,
        ]);

        $resp = curl_exec($ch);
        $status = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
        $error = curl_error($ch);
        curl_close($ch);

        if ($resp === false) {
            throw new \RuntimeException("HTTP transport failed: {$error}");
        }

        return [$status, (string) $resp];
    }

    /**
     * Header block for the streams transport; Content-Type exactly once.
     *
     * @param array<string,string> $headers
     */
    public static function headerLines(array $headers): string
    {
        $lines = '';
        $hasContentType = false;
        foreach ($headers as $k => $v) {
            if (strcasecmp($k, 'Content-Type') === 0) {
                $hasContentType = true;
            }
            $lines .= $k . ': ' . $v . "\r\n";
        }
        if (!$hasContentType) {
            $lines .= "Content-Type: application/json\r\n";
        }

        return $lines;
    }

    /** @return array<string,array<string,mixed>> */
    public static function streamOptions(int $timeout = 10): array
    {
        return [
            'http' => [
                'method' => 'POST',
                'timeout' => $timeout,
                'ignore_errors' => true,
                'follow_location' => 0,
                'max_redirects' => 0,
            ],
            'ssl' => [
                'verify_peer' => true,
                'verify_peer_name' => true,
                'allow_self_signed' => false,
            ],
        ];
    }

    private function viaStreams(string $url, array $headers, string $body): array
    {
        $options = self::streamOptions($this->timeout);
        $options['http']['header'] = self::headerLines($headers);
        $options['http']['content'] = $body;
        $context = stream_context_create($options);

        $resp = @file_get_contents($url, false, $context);
        $status = 0;
        foreach ($http_response_header ?? [] as $line) {
            if (preg_match('#^HTTP/\S+\s+(\d+)#', $line, $m)) {
                $status = (int) $m[1];
            }
        }

        if ($resp === false && $status === 0) {
            throw new \RuntimeException("HTTP transport failed for {$url}");
        }

        return [$status, (string) $resp];
    }
}
