<?php

declare(strict_types=1);

/**
 * Plain assertion harness (no PHPUnit dependency): `php tests/run.php`.
 * Exits non-zero on any failure. Laravel-provider checks self-skip
 * when illuminate is unavailable.
 */

require __DIR__ . '/../vendor/autoload.php';

use OpsCenter\Runtime\Bootstrap;
use OpsCenter\Runtime\CallableTransport;
use OpsCenter\Runtime\Heartbeat;
use OpsCenter\Runtime\Health;
use OpsCenter\Runtime\Metrics;
use OpsCenter\Runtime\Runtime;

$failures = 0;
$checks = 0;

function ok(bool $cond, string $msg): void
{
    global $failures, $checks;
    $checks++;
    if ($cond) {
        echo "ok {$checks} - {$msg}\n";
    } else {
        $failures++;
        echo "FAIL {$checks} - {$msg}\n";
    }
}

function tmpdir(string $name): string
{
    $dir = sys_get_temp_dir() . '/opscenter_php_' . $name . '_' . bin2hex(random_bytes(4));
    mkdir($dir, 0777, true);

    return $dir;
}

function clear_env(array $keys): void
{
    // Every test starts without the fetch-once marker a previous apply set.
    $keys[] = 'OPSCENTER_RUNTIME_BOOTSTRAPPED';
    foreach ($keys as $k) {
        putenv($k);
        unset($_ENV[$k], $_SERVER[$k]);
    }
}

// --- Bootstrap: inactive without URL/endpoint -------------------------------

clear_env(['OPS_CENTER_URL']);
$dir = tmpdir('inactive');
$boot = new Bootstrap(new CallableTransport(fn () => [200, '{}']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback');
ok($boot->apply() === null, 'inactive when no URL and no endpoint file');

// --- Bootstrap: fetch + apply + fallback cleanup -----------------------------

$dir = tmpdir('fetch');
file_put_contents($dir . '/token', "tok123\n");
file_put_contents($dir . '/fallback', json_encode(['bundle' => ['STALE' => '1']]));
$captured = null;
$transport = new CallableTransport(function (string $url, array $headers, string $body) use (&$captured) {
    $captured = [$url, $headers];

    return [200, json_encode(['bundle' => ['APP_KEY' => 'base64:abc', 'DB_PASSWORD' => 'pw']])];
});
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap($transport, $dir . '/token', $dir . '/endpoint', $dir . '/fallback');
$applied = $boot->apply();
ok($applied === ['APP_KEY' => 'base64:abc', 'DB_PASSWORD' => 'pw'], 'bundle applied from live fetch');
ok(getenv('APP_KEY') === 'base64:abc' && ($_ENV['DB_PASSWORD'] ?? null) === 'pw', 'env applied via putenv + $_ENV');
ok($captured[0] === 'https://ops.example.org/api/internal/secrets/bundle', 'bundle endpoint derived from OPS_CENTER_URL');
ok(($captured[1]['Authorization'] ?? '') === 'Bearer tok123', 'boot token sent as bearer');
ok(!file_exists($dir . '/fallback'), 'stale fallback deleted after live fetch');
clear_env(['OPS_CENTER_URL', 'APP_KEY', 'DB_PASSWORD']);

// --- Bootstrap: fallback when fetch fails ------------------------------------

$dir = tmpdir('fallback');
file_put_contents($dir . '/token', 'tok');
file_put_contents($dir . '/fallback', json_encode(['bundle' => ['FALLBACK_KEY' => 'from-fallback']]));
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap(new CallableTransport(fn () => [500, 'err']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', 2);
$applied = $boot->apply();
ok(($applied['FALLBACK_KEY'] ?? null) === 'from-fallback', 'fallback bundle applied when live fetch fails');
ok(!file_exists($dir . '/fallback'), 'fallback consumed (deleted) after apply');
clear_env(['OPS_CENTER_URL', 'FALLBACK_KEY']);

// --- Bootstrap: activated + unreachable + no fallback = throw ----------------

$dir = tmpdir('fail');
file_put_contents($dir . '/token', 'tok');
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap(new CallableTransport(fn () => [503, 'down']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', 1);
$threw = false;
try {
    $boot->apply();
} catch (RuntimeException) {
    $threw = true;
}
ok($threw, 'activated + unreachable + no fallback throws (fail-closed)');
clear_env(['OPS_CENTER_URL']);

// --- Parity / security (same rules as the Elixir and Python libraries) -------

use OpsCenter\Runtime\UrlPolicy;
use OpsCenter\Runtime\StreamTransport;

$noSleep = function (int $s): void {};

// URL without a boot token is a no-op, not an exception
clear_env(['OPS_CENTER_URL', Bootstrap::BOOTSTRAPPED_ENV]);
$dir = tmpdir('notoken');
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap(new CallableTransport(fn () => [200, '{}']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', null, $noSleep);
ok($boot->apply() === null, 'URL without boot token is a silent no-op');
clear_env(['OPS_CENTER_URL']);

// token without URL is a no-op
$dir = tmpdir('nourl');
file_put_contents($dir . '/token', 'tok');
$boot = new Bootstrap(new CallableTransport(fn () => [200, '{}']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', null, $noSleep);
ok($boot->apply() === null, 'boot token without URL is a no-op');

// retry ladder matches Elixir
ok(Bootstrap::DEFAULT_RETRY_DELAYS === [1, 3, 8, 20, 50, 120], 'default retry ladder matches Elixir (1,3,8,20,50,120 s)');
$dir = tmpdir('ladder');
file_put_contents($dir . '/token', 'tok');
file_put_contents($dir . '/fallback', json_encode(['bundle' => ['FB' => '1']]));
putenv('OPS_CENTER_URL=https://ops.example.org');
$slept = [];
$calls = 0;
$boot = new Bootstrap(
    new CallableTransport(function () use (&$calls) { $calls++; return [503, 'down']; }),
    $dir . '/token', $dir . '/endpoint', $dir . '/fallback', null,
    function (int $s) use (&$slept): void { $slept[] = $s; }
);
$boot->apply();
ok($slept === [1, 3, 8, 20, 50, 120] && $calls === 7, 'full ladder walked before falling back');
clear_env(['OPS_CENTER_URL', 'FB', Bootstrap::BOOTSTRAPPED_ENV]);

// malformed fallback is kept, boot fails closed
$dir = tmpdir('malformed');
file_put_contents($dir . '/token', 'tok');
file_put_contents($dir . '/fallback', '{not json');
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap(new CallableTransport(fn () => [503, 'down']), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', [], $noSleep);
$threw = false;
try { $boot->apply(); } catch (RuntimeException) { $threw = true; }
ok($threw && file_exists($dir . '/fallback'), 'malformed fallback is kept and boot fails closed');
clear_env(['OPS_CENTER_URL']);

// marker from a parent process skips the fetch
$dir = tmpdir('marker');
file_put_contents($dir . '/token', 'tok');
putenv('OPS_CENTER_URL=https://ops.example.org');
putenv(Bootstrap::BOOTSTRAPPED_ENV . '=1');
$calls = 0;
$boot = new Bootstrap(new CallableTransport(function () use (&$calls) { $calls++; return [200, '{}']; }), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', null, $noSleep);
ok($boot->apply() === [] && $calls === 0, 'bootstrapped marker skips the fetch (fetch once per container)');
clear_env(['OPS_CENTER_URL', Bootstrap::BOOTSTRAPPED_ENV]);

// successful apply sets the marker
$dir = tmpdir('setmarker');
file_put_contents($dir . '/token', 'tok');
putenv('OPS_CENTER_URL=https://ops.example.org');
$boot = new Bootstrap(new CallableTransport(fn () => [200, json_encode(['bundle' => ['K' => 'v']])]), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', null, $noSleep);
$boot->apply();
ok(getenv(Bootstrap::BOOTSTRAPPED_ENV) === '1', 'successful apply sets the bootstrapped marker');
clear_env(['OPS_CENTER_URL', 'K', Bootstrap::BOOTSTRAPPED_ENV]);

// insecure URL refused without contacting it
$dir = tmpdir('insecure');
file_put_contents($dir . '/token', 'tok');
putenv('OPS_CENTER_URL=http://ops.example.org');
$calls = 0;
$boot = new Bootstrap(new CallableTransport(function () use (&$calls) { $calls++; return [200, '{}']; }), $dir . '/token', $dir . '/endpoint', $dir . '/fallback', [], $noSleep);
$threw = false;
try { $boot->apply(); } catch (RuntimeException) { $threw = true; }
ok($threw && $calls === 0, 'plain http to a public hostname is refused without a request');
clear_env(['OPS_CENTER_URL']);

// URL policy
$good = ['https://ops.example.org/x', 'http://127.0.0.1:4000/x', 'http://localhost/x', 'http://10.1.2.3/x', 'http://172.16.0.1/x', 'http://192.168.1.1/x', 'http://[::1]/x', 'http://[fd00::1]/x'];
$bad = ['http://ops.example.org/x', 'http://203.0.113.5/x', 'http://172.32.0.1/x', 'ftp://10.0.0.1/x', 'nonsense'];
ok(array_reduce($good, fn ($c, $u) => $c && UrlPolicy::allowed($u), true), 'URL policy accepts https + private/loopback http');
ok(array_reduce($bad, fn ($c, $u) => $c && !UrlPolicy::allowed($u), true), 'URL policy refuses public/hostname http and other schemes');
putenv('OPSCENTER_PLAIN_HTTP_HOSTS=ops.bridge.internal');
ok(UrlPolicy::allowed('http://ops.bridge.internal:4000/x'), 'allowlisted plain-http host accepted');
clear_env(['OPSCENTER_PLAIN_HTTP_HOSTS']);

// stream transport sends a single Content-Type header
$h = StreamTransport::headerLines(['Authorization' => 'Bearer t', 'Content-Type' => 'application/json']);
ok(substr_count(strtolower($h), 'content-type:') === 1, 'stream transport sends Content-Type once');
$h = StreamTransport::headerLines(['Authorization' => 'Bearer t']);
ok(substr_count(strtolower($h), 'content-type:') === 1, 'stream transport adds Content-Type when absent');
ok(StreamTransport::streamOptions()['http']['follow_location'] === 0, 'stream transport never follows redirects');
ok(StreamTransport::streamOptions()['ssl']['verify_peer'] === true, 'stream transport verifies TLS peer');

// --- Heartbeat payload --------------------------------------------------------

Runtime::reset();
putenv('HEARTBEAT_PROJECT_SLUG=demo');
putenv('SERVER_NAME=compute1');
putenv('VM_NAME=demo-abc');
$hb = new Heartbeat(new CallableTransport(fn () => [200, '{}']));
$p = $hb->buildPayload();
ok($p['project_slug'] === 'demo' && $p['health'] === 'ok' && $p['placement_name'] === 'default', 'heartbeat identity fields');
ok(!array_key_exists('drain_safe', $p), 'drain_safe omitted when not draining');

Runtime::registerMigrationsPending(fn () => 3);
Runtime::registerDraining(fn () => true);
Runtime::registerDrainSafe(fn () => true);
$p = $hb->buildPayload();
ok(($p['migrations_pending'] ?? null) === 3, 'migrations_pending from probe');
ok(($p['draining'] ?? null) === true && ($p['drain_safe'] ?? null) === true, 'draining + drain_safe when draining');
Runtime::reset();
clear_env(['HEARTBEAT_PROJECT_SLUG', 'SERVER_NAME', 'VM_NAME']);

// --- Metrics ------------------------------------------------------------------

$rows = Metrics::normalize([
    ['name' => 'queue_depth', 'kind' => 'gauge', 'value' => 7, 'labels' => ['q' => 'mail']],
    ['name' => 'bad_row_no_value'],
    ['name' => 'mrr_cents', 'kind' => 'gauge', 'value' => '1200', 'unit' => 'cents', 'scope' => 'app'],
    'not-a-row',
]);
ok(count($rows) === 2 && $rows[1]['value'] === 1200, 'metrics normalize drops invalid rows, casts numerics');

putenv('HEARTBEAT_ENDPOINT=https://ops.example.org/api/internal/heartbeat');
ok(Metrics::endpoint() === 'https://ops.example.org/api/internal/metrics', 'metrics endpoint derived from heartbeat endpoint');
clear_env(['HEARTBEAT_ENDPOINT']);

// --- Health -------------------------------------------------------------------

[$code, $body] = Health::handle();
ok($code === 200 && $body['status'] === 'ok', 'health is 200 ok without DB');

// --- Laravel provider (optional) ----------------------------------------------

if (class_exists(\OpsCenter\Runtime\Laravel\RuntimeServiceProvider::class)) {
    ok(true, 'Laravel provider class loads (illuminate present)');
    ok(is_subclass_of(\OpsCenter\Runtime\Laravel\HeartbeatCommand::class, \Illuminate\Console\Command::class), 'HeartbeatCommand extends Illuminate Console Command');
} else {
    echo "skip - illuminate not installed (provider tests need composer install with require-dev)\n";
}

echo "\n{$checks} checks, {$failures} failures\n";
exit($failures > 0 ? 1 : 0);
