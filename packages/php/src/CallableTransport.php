<?php

declare(strict_types=1);

namespace OpsCenter\Runtime;

/** Test double: wraps a callable fn(string,array,string):[int,string]. */
final class CallableTransport implements HttpTransport
{
    /** @var callable */
    private $fn;

    public function __construct(callable $fn)
    {
        $this->fn = $fn;
    }

    public function post(string $url, array $headers, string $body): array
    {
        return ($this->fn)($url, $headers, $body);
    }
}
