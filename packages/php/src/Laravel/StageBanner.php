<?php

declare(strict_types=1);

namespace OpsCenter\Runtime\Laravel;

use Closure;
use OpsCenter\Runtime\Stage;

/**
 * B-26: the TEST banner and `[TEST] ` tab title on every HTML page of a test
 * site. RuntimeServiceProvider pushes it as global middleware, so login and
 * error pages get it too; no app code is needed.
 */
final class StageBanner
{
    public function handle(mixed $request, Closure $next): mixed
    {
        $response = $next($request);

        if (is_object($response)) {
            Stage::rewriteResponse($response);
        }

        return $response;
    }
}
