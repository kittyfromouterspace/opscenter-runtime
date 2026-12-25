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

// --- Cron check-ins (kind C) ----------------------------------------------------

use OpsCenter\Runtime\CronCheckin;

putenv('HEARTBEAT_ENDPOINT=https://ops.example.org/api/internal/heartbeat');
putenv('HEARTBEAT_TOKEN=hb-token');
clear_env(['CRON_CHECKIN_ENDPOINT']);

ok(CronCheckin::url('nightly-export') === 'https://ops.example.org/api/internal/crons/nightly-export/checkin', 'checkin url derived from heartbeat endpoint');
ok(CronCheckin::url('a b/c') === 'https://ops.example.org/api/internal/crons/a%20b%2Fc/checkin', 'checkin url encodes the name');
putenv('CRON_CHECKIN_ENDPOINT=http://10.0.0.5:4000/api/internal/crons/');
ok(CronCheckin::url('job') === 'http://10.0.0.5:4000/api/internal/crons/job/checkin', 'CRON_CHECKIN_ENDPOINT overrides');
clear_env(['CRON_CHECKIN_ENDPOINT']);

$calls = [];
$rec = new CallableTransport(function (string $url, array $headers, string $body) use (&$calls) {
    $calls[] = [$url, $headers, json_decode($body, true)];
    return [202, '{}'];
});
$c = new CronCheckin($rec);
ok($c->ping('job', 'fail', 12, 'TimeoutError') === true, 'ping returns true on 2xx');
ok($calls[0][1]['Authorization'] === 'Bearer hb-token', 'ping sends the heartbeat bearer');
ok($calls[0][2] === ['status' => 'fail', 'duration_ms' => 12, 'error' => 'TimeoutError'], 'ping body: status, duration, error class');
$calls = [];
$c->ping('job', 'fail', null, 'user jane@example.org broke it');
ok($calls[0][2] === ['status' => 'fail'], 'ping drops an error that is not a class name');
$calls = [];
ok($c->ping('job', 'done') === false && $calls === [], 'ping refuses an unknown status');

$boom = new CronCheckin(new CallableTransport(fn () => throw new \RuntimeException('down')));
ok($boom->ping('job', 'start') === false, 'ping never throws on a transport error');
ok((new CronCheckin(new CallableTransport(fn () => [403, ''])))->ping('job', 'start') === false, 'ping is false on non-2xx');

$calls = [];
ok($c->wrap('job', fn () => 'done') === 'done', 'wrap returns the job result');
ok(array_map(fn ($x) => $x[2]['status'], $calls) === ['start', 'success'] && is_int($calls[1][2]['duration_ms']), 'wrap: start then success with duration');

final class ExportFailed extends \RuntimeException {}
$calls = [];
$thrown = null;
try {
    $c->wrap('job', fn () => throw new ExportFailed('row 17: Jane Doe'));
} catch (ExportFailed $e) {
    $thrown = $e;
}
$last = end($calls)[2];
ok($thrown !== null && $last['status'] === 'fail' && $last['error'] === 'ExportFailed', 'wrap: fail with the class, job exception rethrown');
ok(!str_contains(json_encode($calls), 'Jane'), 'wrap never sends the exception message');
ok((new CronCheckin(new CallableTransport(fn () => throw new \RuntimeException('down'))))->wrap('job', fn () => 7) === 7, 'a check-in outage never fails the job');

// Laravel scheduler: before / onSuccess / onFailure hooks on the event.
$event = new class {
    public array $hooks = [];
    public function before(callable $f): static { $this->hooks['before'] = $f; return $this; }
    public function onSuccess(callable $f): static { $this->hooks['success'] = $f; return $this; }
    public function onFailure(callable $f): static { $this->hooks['failure'] = $f; return $this; }
};
$calls = [];
ok($c->hooks($event, 'nightly-export') === $event, 'hooks returns the event for chaining');
($event->hooks['before'])();
($event->hooks['success'])();
($event->hooks['failure'])();
ok(array_map(fn ($x) => $x[2]['status'], $calls) === ['start', 'success', 'fail'], 'hooks: before=start, onSuccess=success, onFailure=fail');

// Two scheduled events wired to one instance can overlap: each keeps its own start.
$mk = fn () => new class {
    public array $hooks = [];
    public function before(callable $f): static { $this->hooks['before'] = $f; return $this; }
    public function onSuccess(callable $f): static { $this->hooks['success'] = $f; return $this; }
    public function onFailure(callable $f): static { $this->hooks['failure'] = $f; return $this; }
};
[$slow, $fast] = [$mk(), $mk()];
$c->hooks($slow, 'slow-export');
$c->hooks($fast, 'fast-report');
$calls = [];
($slow->hooks['before'])();
usleep(300_000);
($fast->hooks['before'])();
usleep(20_000);
($fast->hooks['success'])();
($slow->hooks['success'])();
$done = array_values(array_filter($calls, fn ($x) => $x[2]['status'] === 'success'));
ok(count($done) === 2 && $done[0][2]['duration_ms'] < 250, 'hooks: the overlapping fast event is timed from its own start');
ok(count($done) === 2 && $done[1][2]['duration_ms'] >= 300, 'hooks: the slow event keeps its start when another event starts on the same instance');

clear_env(['HEARTBEAT_TOKEN']);
$calls = [];
ok($c->ping('job', 'success') === false && $calls === [], 'ping is a no-op without a token');
clear_env(['HEARTBEAT_ENDPOINT']);

// --- Health -------------------------------------------------------------------

[$code, $body] = Health::handle();
ok($code === 200 && $body['status'] === 'ok', 'health is 200 ok without DB');

// --- Syslog: where Laravel logs go ------------------------------------------------

use OpsCenter\Runtime\Syslog;

clear_env(['SYSLOG_HOST', 'SYSLOG_PORT', 'OPSCENTER_APP_NAME', 'HEARTBEAT_PROJECT_SLUG']);
$routes = "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n"
    . "eth0\t0002A8C0\t00000000\t0001\t0\t0\t0\t00FFFFFF\t0\t0\t0\n"
    . "eth0\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\t0\t0\t0\n";
ok(Syslog::gatewayFromRouteTable($routes) === '192.168.1.1', 'syslog: gateway parsed from the default route (little-endian hex)');
ok(Syslog::gatewayFromRouteTable("Iface\tDestination\tGateway\n") === null, 'syslog: no default route, no gateway');

$dir = tmpdir('routes');
file_put_contents($dir . '/route', $routes);
ok(Syslog::host($dir . '/route') === '192.168.1.1', 'syslog: host falls back to the gateway');
ok(Syslog::host($dir . '/missing') === '127.0.0.1', 'syslog: host falls back to loopback without a route table');
putenv('SYSLOG_HOST=172.20.1.1');
ok(Syslog::host($dir . '/route') === '172.20.1.1', 'syslog: SYSLOG_HOST wins');

ok(Syslog::port() === 514, 'syslog: port 514 by default');
putenv('SYSLOG_PORT=5514');
ok(Syslog::port() === 5514, 'syslog: SYSLOG_PORT wins');

ok(Syslog::appName() === 'php', 'syslog: app name falls back to php');
putenv('HEARTBEAT_PROJECT_SLUG=space');
ok(Syslog::appName() === 'space', 'syslog: app name is the project slug');
putenv('OPSCENTER_APP_NAME=space-worker');
ok(Syslog::appName() === 'space-worker', 'syslog: OPSCENTER_APP_NAME wins');

$ch = Syslog::laravelChannel($dir . '/route');
ok($ch['driver'] === 'monolog' && $ch['handler'] === 'OpsCenter\Runtime\Monolog\UdpSyslogHandler', 'syslog: channel uses the stream-based UDP handler (no ext-sockets)');
ok($ch['handler_with']['host'] === '172.20.1.1' && $ch['handler_with']['port'] === 5514, 'syslog: channel host and port');
ok($ch['handler_with']['ident'] === 'space-worker' && $ch['handler_with']['facility'] === LOG_LOCAL0, 'syslog: channel ident and facility');
ok(($ch['level'] ?? null) === 'info', 'syslog: info and above by default');
putenv('LOG_LEVEL=debug');
ok(Syslog::laravelChannel($dir . '/route')['level'] === 'debug', 'syslog: LOG_LEVEL wins');
clear_env(['SYSLOG_HOST', 'SYSLOG_PORT', 'OPSCENTER_APP_NAME', 'HEARTBEAT_PROJECT_SLUG', 'LOG_LEVEL']);

if (class_exists(\Monolog\Logger::class)) {
    $sock = stream_socket_server('udp://127.0.0.1:0', $errno, $errstr, STREAM_SERVER_BIND);
    $port = (int) substr(strrchr(stream_socket_get_name($sock, false), ':'), 1);
    stream_set_timeout($sock, 2);
    putenv('SYSLOG_HOST=127.0.0.1');
    putenv('SYSLOG_PORT=' . $port);
    putenv('HEARTBEAT_PROJECT_SLUG=space');
    $c = Syslog::laravelChannel();
    $handler = new $c['handler'](...$c['handler_with']);
    $logger = new \Monolog\Logger('production', [$handler]);
    $logger->error('payment webhook failed', ['order' => 42]);
    $buf = stream_socket_recvfrom($sock, 8192);
    ok(is_string($buf) && preg_match('/^<131>\w{3} [ \d]\d \d\d:\d\d:\d\d \S+ space\[\d+\]: .*payment webhook failed/', $buf) === 1, 'syslog: a record arrives over UDP as RFC 3164 from the app');
    fclose($sock);
    ok(!extension_loaded('sockets'), 'syslog: delivered without ext-sockets');
    ok(\OpsCenter\Runtime\Monolog\UdpSyslogHandler::bsdTimestamp(1767225600 + 3 * 86400 + 3723) === 'Jan  4 01:02:03', 'syslog: BSD timestamp pads the day with a space');
    clear_env(['SYSLOG_HOST', 'SYSLOG_PORT', 'HEARTBEAT_PROJECT_SLUG']);
} else {
    echo "skip - monolog not installed (UDP delivery test needs composer install with require-dev)\n";
}

// --- VictoriaLogs: JSON lines with service (B-62, parity with Elixir B-313) -----

use OpsCenter\Runtime\VictoriaLogs;

$vlVars = ['VICTORIALOGS_URL', 'HEARTBEAT_PROJECT_SLUG', 'OPSCENTER_APP_NAME', 'ARTIFACT_HASH', 'SYSLOG_HOST', 'SYSLOG_PORT', 'LOG_LEVEL', 'OPS_CENTER_ENVIRONMENT', 'OPS_CENTER_ENV_PAIR'];
clear_env($vlVars);
ok(VictoriaLogs::ingestUrl() === null, 'vl: no ingest URL without VICTORIALOGS_URL');
putenv('VICTORIALOGS_URL=http://172.20.1.1:9428/');
ok(VictoriaLogs::ingestUrl() === 'http://172.20.1.1:9428/insert/jsonline', 'vl: ingest URL from VICTORIALOGS_URL, trailing slash dropped');
putenv('VICTORIALOGS_URL=ftp://x');
ok(VictoriaLogs::ingestUrl() === null, 'vl: a non-http URL is not used');
putenv('VICTORIALOGS_URL=not a url');
ok(VictoriaLogs::ingestUrl() === null, 'vl: garbage is not used');
clear_env($vlVars);

ok(VictoriaLogs::service() === 'php' && VictoriaLogs::component() === 'app', 'vl: service php and component app by default');
putenv('OPSCENTER_APP_NAME=worker');
ok(VictoriaLogs::service() === 'worker', 'vl: OPSCENTER_APP_NAME is the service without a project slug');
putenv('HEARTBEAT_PROJECT_SLUG=example_app');
ok(VictoriaLogs::service() === 'example_app' && VictoriaLogs::component() === 'worker', 'vl: the project slug is the service, the app name the component');
clear_env($vlVars);

ok(VictoriaLogs::artifactHash('example-app-0123456789ab') === '0123456789ab', 'vl: artifact hash from the VM name');
ok(VictoriaLogs::artifactHash('laptop') === null, 'vl: no artifact hash from a plain hostname');
putenv('ARTIFACT_HASH=fedcba9876543210ffff');
ok(VictoriaLogs::artifactHash('example-app-0123456789ab') === 'fedcba987654', 'vl: ARTIFACT_HASH wins, cut to 12');
clear_env($vlVars);

ok(VictoriaLogs::level('ERROR') === 'error' && VictoriaLogs::level('Warning') === 'warning' && VictoriaLogs::level('nope') === 'info', 'vl: level names as in Elixir');

$entry = VictoriaLogs::entry('payment captured', 'warning', 1766656800.123456, 'example_app', 'example-app-0123456789ab', 'app', '0123456789ab');
ok($entry === [
    '_msg' => 'payment captured',
    '_time' => '2025-12-25T10:00:00.123456Z',
    'level' => 'warning',
    'service' => 'example_app',
    'host' => 'example-app-0123456789ab',
    'source' => 'app',
    'component' => 'app',
    'artifact_hash' => '0123456789ab',
], 'vl: an entry carries the B-313 fields');
ok(!array_key_exists('artifact_hash', VictoriaLogs::entry('x', 'info', 0.0, 's', 'h', 'app', null)), 'vl: empty fields are left out');

// B-64: environment and pair from the variables core sets.
ok(VictoriaLogs::environment() === null && VictoriaLogs::envPair() === null, 'vl: no environment or pair without the variables');
putenv('OPS_CENTER_ENVIRONMENT=test');
putenv('OPS_CENTER_ENV_PAIR=example_app');
ok(VictoriaLogs::environment() === 'test' && VictoriaLogs::envPair() === 'example_app', 'vl: environment and pair from OPS_CENTER_ENVIRONMENT / OPS_CENTER_ENV_PAIR');
clear_env($vlVars);
$envEntry = VictoriaLogs::entry('x', 'error', 0.0, 'example_app_test', 'h', 'app', null, 'test', 'example_app');
ok(($envEntry['environment'] ?? null) === 'test' && ($envEntry['env_pair'] ?? null) === 'example_app', 'vl: an entry carries environment and env_pair when given');
$bareEntry = VictoriaLogs::entry('x', 'info', 0.0, 's', 'h', 'app', null);
ok(!array_key_exists('environment', $bareEntry) && !array_key_exists('env_pair', $bareEntry), 'vl: no environment fields without values');

putenv('VICTORIALOGS_URL=http://172.20.1.1:9428');
putenv('OPS_CENTER_ENVIRONMENT=live');
putenv('OPS_CENTER_ENV_PAIR=example_app');
$evc = Syslog::laravelChannel($dir . '/route');
ok(($evc['handler_with']['environment'] ?? null) === 'live' && ($evc['handler_with']['envPair'] ?? null) === 'example_app', 'vl: channel passes environment and pair to the handler');
clear_env($vlVars);
$nvc = Syslog::laravelChannel($dir . '/route');
ok(($nvc['handler_with']['environment'] ?? null) === null && ($nvc['handler_with']['envPair'] ?? null) === null, 'vl: channel passes no environment or pair without the variables');
clear_env($vlVars);

// The opscenter channel picks JSON when VICTORIALOGS_URL is usable.
putenv('VICTORIALOGS_URL=http://172.20.1.1:9428');
putenv('HEARTBEAT_PROJECT_SLUG=example_app');
putenv('SYSLOG_HOST=172.20.1.1');
$vc = Syslog::laravelChannel($dir . '/route');
ok($vc['handler'] === 'OpsCenter\Runtime\Monolog\VictoriaLogsHandler', 'vl: channel uses the VictoriaLogs handler with VICTORIALOGS_URL');
ok($vc['handler_with']['url'] === 'http://172.20.1.1:9428/insert/jsonline' && $vc['handler_with']['service'] === 'example_app', 'vl: channel url and service');
ok($vc['handler_with']['fallbackHost'] === '172.20.1.1' && $vc['handler_with']['fallbackPort'] === 514 && $vc['handler_with']['ident'] === 'example_app', 'vl: channel keeps syslog as the fallback');
ok(($vc['formatter'] ?? null) === 'default' && ($vc['level'] ?? null) === 'info', 'vl: channel keeps the handler formatter, info by default');
clear_env($vlVars);
ok(Syslog::laravelChannel($dir . '/route')['handler'] === 'OpsCenter\Runtime\Monolog\UdpSyslogHandler', 'vl: channel falls back to UDP syslog without VICTORIALOGS_URL');

if (class_exists(\Monolog\Logger::class)) {
    $posts = [];
    $transport = new CallableTransport(function (string $url, array $headers, string $body) use (&$posts) {
        $posts[] = [$url, $headers, $body];

        return [204, ''];
    });
    $vh = new \OpsCenter\Runtime\Monolog\VictoriaLogsHandler(
        url: 'http://127.0.0.1:9/insert/jsonline',
        service: 'example_app',
        component: 'app',
        host: 'example-app-0123456789ab',
        artifactHash: '0123456789ab',
        transport: $transport,
    );
    $vlog = new \Monolog\Logger('production', [$vh]);
    $vlog->error('payment webhook failed', ['order' => 42]);
    ok(count($posts) === 1 && $posts[0][0] === 'http://127.0.0.1:9/insert/jsonline', 'vl: one POST per record to the ingest URL');
    ok(($posts[0][1]['Content-Type'] ?? null) === 'application/stream+json', 'vl: stream+json content type');
    $line = json_decode($posts[0][2], true);
    ok(is_array($line) && $line['level'] === 'error' && $line['service'] === 'example_app' && $line['source'] === 'app'
        && $line['host'] === 'example-app-0123456789ab' && $line['artifact_hash'] === '0123456789ab', 'vl: the line carries the B-313 fields');
    ok(str_contains($line['_msg'] ?? '', 'payment webhook failed') && str_contains($line['_msg'], '"order":42'), 'vl: _msg holds the message and its context');
    ok(!str_ends_with($line['_msg'], "\n") && preg_match('/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z$/', $line['_time'] ?? '') === 1, 'vl: no trailing newline, ISO UTC time');

    $posts = [];
    $evh = new \OpsCenter\Runtime\Monolog\VictoriaLogsHandler(
        url: 'http://127.0.0.1:9/insert/jsonline',
        service: 'example_app_test',
        transport: $transport,
        environment: 'test',
        envPair: 'example_app',
    );
    (new \Monolog\Logger('production', [$evh]))->error('env line');
    $eline = json_decode($posts[0][2] ?? '', true);
    ok(is_array($eline) && ($eline['environment'] ?? null) === 'test' && ($eline['env_pair'] ?? null) === 'example_app', 'vl: the handler line carries environment and env_pair (B-64)');
    ok(!array_key_exists('environment', $line) && !array_key_exists('env_pair', $line), 'vl: a handler without them sends neither field');

    $posts = [];
    $vh->handleBatch([
        new \Monolog\LogRecord(new \DateTimeImmutable(), 'production', \Monolog\Level::Info, 'one'),
        new \Monolog\LogRecord(new \DateTimeImmutable(), 'production', \Monolog\Level::Warning, 'two'),
    ]);
    ok(count($posts) === 1 && count(explode("\n", $posts[0][2])) === 2, 'vl: a batch is one POST with one line per record');

    foreach (['throws' => fn () => throw new \RuntimeException('down'), 'status 500' => fn () => [500, 'no']] as $case => $fn) {
        $fellBack = new \ArrayObject();
        $fallback = new class ($fellBack) extends \Monolog\Handler\AbstractProcessingHandler {
            public function __construct(private \ArrayObject $sink) { parent::__construct(); }
            protected function write(\Monolog\LogRecord $record): void { $this->sink->append($record->message); }
        };
        $failing = new \OpsCenter\Runtime\Monolog\VictoriaLogsHandler(
            url: 'http://127.0.0.1:9/insert/jsonline',
            service: 'example_app',
            transport: new CallableTransport($fn),
            fallback: $fallback,
        );
        $threw = false;
        try {
            (new \Monolog\Logger('production', [$failing]))->error('kept line');
        } catch (\Throwable) {
            $threw = true;
        }
        ok(!$threw && $fellBack->getArrayCopy() === ['kept line'], "vl: a failed POST ({$case}) goes to the syslog fallback, nothing throws");
    }

    // End to end: the channel config builds a handler that reaches an HTTP
    // listener (a child PHP process that records one request).
    $e2e = tmpdir('vl_e2e');
    $listener = <<<'PHPL'
$srv = stream_socket_server('tcp://127.0.0.1:0', $errno, $errstr);
file_put_contents($argv[1] . '/port', substr(strrchr(stream_socket_get_name($srv, false), ':'), 1));
$conn = @stream_socket_accept($srv, 10);
$req = '';
if ($conn) {
    stream_set_timeout($conn, 5);
    while (!str_contains($req, "\r\n\r\n") && !feof($conn)) { $req .= fread($conn, 8192); }
    [$head, $body] = array_pad(explode("\r\n\r\n", $req, 2), 2, '');
    $len = preg_match('/Content-Length:\s*(\d+)/i', $head, $m) ? (int) $m[1] : 0;
    while (strlen($body) < $len && !feof($conn)) { $body .= fread($conn, 8192); }
    fwrite($conn, "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    fclose($conn);
    file_put_contents($argv[1] . '/request', $head . "\r\n\r\n" . $body);
}
PHPL;
    $proc = proc_open([PHP_BINARY, '-r', $listener, $e2e], [], $pipes);
    for ($i = 0; $i < 100 && !is_file($e2e . '/port'); $i++) {
        usleep(50_000);
    }
    putenv('VICTORIALOGS_URL=http://127.0.0.1:' . trim((string) @file_get_contents($e2e . '/port')));
    putenv('HEARTBEAT_PROJECT_SLUG=example_app');
    putenv('OPS_CENTER_ENVIRONMENT=live');
    $cc = Syslog::laravelChannel();
    $h = new $cc['handler'](...$cc['handler_with']);
    (new \Monolog\Logger('production', [$h]))->warning('end to end');
    proc_close($proc);
    $req = (string) @file_get_contents($e2e . '/request');
    $got = json_decode((string) (explode("\r\n\r\n", $req, 2)[1] ?? ''), true);
    ok(str_starts_with($req, 'POST /insert/jsonline') && is_array($got) && $got['service'] === 'example_app'
        && $got['level'] === 'warning' && str_contains($got['_msg'], 'end to end'), 'vl: a record logged through the channel reaches VictoriaLogs over HTTP');
    ok(is_array($got) && ($got['environment'] ?? null) === 'live' && !array_key_exists('env_pair', $got), 'vl: the channel record carries the environment end to end (B-64)');
    clear_env($vlVars);
} else {
    echo "skip - monolog not installed (VictoriaLogs handler tests need composer install with require-dev)\n";
}

// --- Stage: TEST banner, tab title, mail subject (B-26) ------------------------

$stageVars = ['OPS_CENTER_STAGE', 'OPS_CENTER_TEST_DATA'];
clear_env($stageVars);
ok(\OpsCenter\Runtime\Stage::isTest() === true, 'stage: unset counts as test');
putenv('OPS_CENTER_STAGE=staging');
ok(\OpsCenter\Runtime\Stage::isTest() === true, 'stage: anything but production is test');
putenv('OPS_CENTER_STAGE=production');
ok(\OpsCenter\Runtime\Stage::isTest() === false, 'stage: production is not test');
$prodHtml = '<html><head><title>Shop</title></head><body>hi</body></html>';
ok(\OpsCenter\Runtime\Stage::inject($prodHtml) === $prodHtml, 'stage: production leaves the page alone');
ok(\OpsCenter\Runtime\Stage::subject('Welcome') === 'Welcome', 'stage: production leaves the subject alone');

putenv('OPS_CENTER_STAGE=test');
ok(\OpsCenter\Runtime\Stage::bannerText() === 'TEST', 'stage: banner says only TEST by default');
putenv('OPS_CENTER_TEST_DATA=masked');
ok(\OpsCenter\Runtime\Stage::bannerText() === 'TEST: dati non reali / not real data', 'stage: banner claims masked data only when told');
putenv('OPS_CENTER_TEST_DATA');

$html = '<html><head><title>Shop</title></head><body class="x">hi</body></html>';
$out = \OpsCenter\Runtime\Stage::inject($html);
ok(preg_match('#<body class="x"><div id="opscenter-stage-banner" role="status"[^>]*>TEST</div>hi#', $out) === 1, 'stage: banner right after <body ...>');
ok(str_contains($out, '<title>[TEST] Shop</title>'), 'stage: title gets [TEST]');
ok(\OpsCenter\Runtime\Stage::inject($out) === $out, 'stage: inject is idempotent');
ok(\OpsCenter\Runtime\Stage::inject('partial <div>') === 'partial <div>', 'stage: no <body>, no change');
ok(\OpsCenter\Runtime\Stage::subject('Welcome') === '[TEST] Welcome', 'stage: subject gets [TEST]');
ok(\OpsCenter\Runtime\Stage::subject('[TEST] Welcome') === '[TEST] Welcome', 'stage: subject prefix once');

final class StageFakeHeaders
{
    public function __construct(private array $h) {}
    public function get(string $k): ?string { return $this->h[strtolower($k)] ?? null; }
}
final class StageFakeResponse
{
    public StageFakeHeaders $headers;
    public function __construct(private string $content, array $headers) { $this->headers = new StageFakeHeaders($headers); }
    public function getContent(): string|false { return $this->content; }
    public function setContent(?string $c): static { $this->content = (string) $c; return $this; }
}
$r = new StageFakeResponse($html, ['content-type' => 'text/html; charset=UTF-8']);
\OpsCenter\Runtime\Stage::rewriteResponse($r);
ok(str_contains($r->getContent(), 'opscenter-stage-banner'), 'stage: an HTML response is rewritten');
$j = new StageFakeResponse('{"a":"<body>"}', ['content-type' => 'application/json']);
\OpsCenter\Runtime\Stage::rewriteResponse($j);
ok($j->getContent() === '{"a":"<body>"}', 'stage: a JSON response is not');
$g = new StageFakeResponse('<body>x</body>', ['content-type' => 'text/html', 'content-encoding' => 'gzip']);
\OpsCenter\Runtime\Stage::rewriteResponse($g);
ok($g->getContent() === '<body>x</body>', 'stage: an encoded response is not');
// Like Illuminate\Http\Response: setContent() overwrites the public $original
// (the View, which tests and view data read), so the rewrite must keep it.
final class StageFakeLaravelResponse
{
    public StageFakeHeaders $headers;
    public mixed $original;
    public int $sets = 0;
    public function __construct(private string $content, object $view) { $this->headers = new StageFakeHeaders(['content-type' => 'text/html']); $this->original = $view; }
    public function getContent(): string|false { return $this->content; }
    public function setContent(mixed $c): static { $this->sets++; $this->original = $c; $this->content = (string) $c; return $this; }
}
$view = new \stdClass();
$l = new StageFakeLaravelResponse($html, $view);
\OpsCenter\Runtime\Stage::rewriteResponse($l);
ok(str_contains($l->getContent(), 'opscenter-stage-banner') && $l->original === $view, 'stage: a rewritten Laravel response keeps its original view');
$n = new StageFakeLaravelResponse('no body here', $view);
\OpsCenter\Runtime\Stage::rewriteResponse($n);
ok($n->sets === 0 && $n->original === $view, 'stage: an unchanged response is not touched');
ok(str_contains(\OpsCenter\Runtime\Stage::bufferCallback('<body>x</body>'), 'opscenter-stage-banner'), 'stage: the plain-PHP output buffer injects the banner');
clear_env($stageVars);

// --- Laravel provider (optional) ----------------------------------------------

if (class_exists(\OpsCenter\Runtime\Laravel\RuntimeServiceProvider::class)) {
    ok(true, 'Laravel provider class loads (illuminate present)');
    ok(is_subclass_of(\OpsCenter\Runtime\Laravel\HeartbeatCommand::class, \Illuminate\Console\Command::class), 'HeartbeatCommand extends Illuminate Console Command');

    $app = new \Illuminate\Container\Container();
    $config = new \Illuminate\Config\Repository(['logging' => ['channels' => ['single' => ['driver' => 'single']]]]);
    $app->instance('config', $config);
    \OpsCenter\Runtime\Laravel\RuntimeServiceProvider::defineLogChannel($config);
    ok(($config->get('logging.channels.opscenter.handler') ?? null) === 'OpsCenter\Runtime\Monolog\UdpSyslogHandler', 'provider defines the opscenter log channel');
    ok($config->get('logging.channels.single.driver') === 'single', 'provider leaves the other channels alone');
    $config->set('logging.channels.opscenter', ['driver' => 'custom', 'via' => 'App\Logging\Mine']);
    \OpsCenter\Runtime\Laravel\RuntimeServiceProvider::defineLogChannel($config);
    ok($config->get('logging.channels.opscenter.driver') === 'custom', 'provider keeps an opscenter channel the app defines itself');

    // B-26: stage wiring with a fake HTTP kernel and event dispatcher
    $stageApp = new \Illuminate\Container\Container();
    $fakeKernel = new class () {
        public array $pushed = [];
        public function pushMiddleware(string $m): static { $this->pushed[] = $m; return $this; }
    };
    $fakeEvents = new class () {
        public array $listeners = [];
        public function listen(string $e, callable $l): void { $this->listeners[$e] = $l; }
    };
    $stageApp->instance('Illuminate\Contracts\Http\Kernel', $fakeKernel);
    $stageApp->instance('events', $fakeEvents);
    putenv('OPS_CENTER_STAGE=test');
    \OpsCenter\Runtime\Laravel\RuntimeServiceProvider::wireStage($stageApp);
    ok($fakeKernel->pushed === [\OpsCenter\Runtime\Laravel\StageBanner::class], 'stage: provider pushes the banner middleware on a test site');
    $mail = new class () {
        private ?string $s = 'Your booking';
        public function getSubject(): ?string { return $this->s; }
        public function subject(string $s): static { $this->s = $s; return $this; }
    };
    ($fakeEvents->listeners['Illuminate\Mail\Events\MessageSending'] ?? static fn () => null)((object) ['message' => $mail]);
    ok($mail->getSubject() === '[TEST] Your booking', 'stage: provider prefixes outgoing mail subjects');
    $prodKernel = new class () {
        public array $pushed = [];
        public function pushMiddleware(string $m): static { $this->pushed[] = $m; return $this; }
    };
    $prodApp = new \Illuminate\Container\Container();
    $prodApp->instance('Illuminate\Contracts\Http\Kernel', $prodKernel);
    putenv('OPS_CENTER_STAGE=production');
    \OpsCenter\Runtime\Laravel\RuntimeServiceProvider::wireStage($prodApp);
    ok($prodKernel->pushed === [], 'stage: provider wires nothing in production');
    putenv('OPS_CENTER_STAGE');
} else {
    echo "skip - illuminate not installed (provider tests need composer install with require-dev)\n";
}

echo "\n{$checks} checks, {$failures} failures\n";
exit($failures > 0 ? 1 : 0);
