<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/**
 * Transport abstraction so bootstrap/heartbeat/metrics are testable
 * without a network (tests inject a CallableTransport; production
 * uses StreamTransport — curl when ext-curl is present, PHP streams
 * otherwise).
 */
interface HttpTransport
{
    /**
     * @param array<string,string> $headers
     * @return array{0:int,1:string} [status, body]
     */
    public function post(string $url, array $headers, string $body): array;
}
