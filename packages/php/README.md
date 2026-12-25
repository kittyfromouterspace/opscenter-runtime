# ops-center/runtime (PHP)

OpsCenter Runtime integration library for PHP/Laravel apps — parity
with the Elixir `ops_center_runtime` and Python `opscenter-runtime`:
sealed-secret bootstrap, heartbeat, `/health`, metrics (schema v1).

## Install

The package is not on Packagist. It is published as its own repository,
`kittyfromouterspace/opscenter-runtime-php` (split from `packages/php` of
the monorepo at each release, signed tags). Add it as a VCS repository and
require a tag:

```json
"repositories": [
    { "type": "vcs", "url": "https://github.com/kittyfromouterspace/opscenter-runtime-php" }
],
"require": {
    "ops-center/runtime": "^1.1.2"
}
```

Use the https URL: the OpsCenter builder fetches over https only.

## Laravel

1. First line of `bootstrap/app.php` (before the Application is
   constructed, so config loading sees the bundle):

   ```php
   \OpsCenter\Runtime\Bootstrap::run();
   ```

2. Register the provider in `bootstrap/providers.php` (or rely on
   package discovery):

   ```php
   OpsCenter\Runtime\Laravel\RuntimeServiceProvider::class,
   ```

   This wires `/health`, `opscenter:heartbeat` / `opscenter:metrics`
   artisan commands, and default probes (migrations pending from
   files vs the migrations table; drain-safe from queue size).
   Register your own probes via `OpsCenter\Runtime\Runtime`
   statics when needed.

3. Logging: set `LOG_CHANNEL=opscenter` (OpsCenter does this for the
   laravel stack). The provider defines that channel, level `LOG_LEVEL`
   (default info):
   - with `VICTORIALOGS_URL` (OpsCenter sets it): JSON lines POSTed to
     `$VICTORIALOGS_URL/insert/jsonline`, the Elixir runtime's fields
     (B-313): `_msg` (channel, level, message and context), `_time`,
     `level`, `service` (`HEARTBEAT_PROJECT_SLUG`, else
     `OPSCENTER_APP_NAME`), `host` (the VM hostname), `source: app`,
     `component` (`OPSCENTER_APP_NAME`, else `app`), `artifact_hash`
     (`ARTIFACT_HASH`, else the hostname's `-<12 hex>`), and when OpsCenter
     sets them `environment` (`OPS_CENTER_ENVIRONMENT`: `test` / `live`)
     and `env_pair` (`OPS_CENTER_ENV_PAIR`: the live project's slug of a
     test/live pair) (B-64). One POST per
     record (1 s connect, 2 s total); a failed POST sends the record as UDP
     syslog instead. Plain http goes only to loopback and private IPs
     (`UrlPolicy`);
   - without it: RFC 3164 syslog over UDP to the host (`SYSLOG_HOST`, else
     the default gateway; port `SYSLOG_PORT`, else 514), app name
     `HEARTBEAT_PROJECT_SLUG` (`OPSCENTER_APP_NAME` overrides).
   Neither needs `ext-sockets` or `ext-curl`. Laravel's own `syslog` channel writes to a local
   syslog daemon, which the guest VM does not run, so its lines are lost.
   An app that defines `logging.channels.opscenter` itself keeps its own.

4. Guest supervisor (see the ops-center shim examples): run
   `php artisan opscenter:heartbeat --interval=60` and
   `opscenter:metrics --interval=60` as long-lived processes.

## TEST banner (B-26)

On a test site every HTML page gets a fixed banner right after `<body>`,
`[TEST] ` before its title, and every mail gets `[TEST] ` before its subject.

- **Laravel:** automatic. The service provider pushes a global middleware
  (login and error pages included) and listens to `MessageSending`.
- **Plain PHP:** call `\OpsCenter\Runtime\Stage::startOutputBuffer();` first
  thing in the front controller, and pass subjects through
  `Stage::subject($subject)`.

The banner says `TEST`, or `TEST: dati non reali / not real data` once
`OPS_CENTER_TEST_DATA=masked` is set (do that only after an anonymised copy
has replaced the data). Test means `OPS_CENTER_STAGE` is anything but
`production`, unset included; Ops Center sets it for every project.

Non-HTML, streamed and already-encoded responses are left alone. A strict
`style-src` Content-Security-Policy without `'unsafe-inline'` hides the
banner's styling; allow it, or style `#opscenter-stage-banner` yourself.

## Cron check-ins

For a job the app schedules itself, declare a check-in cron in OpsCenter
(`set_cron kind: "checkin"`) and report each run. OpsCenter alerts
(`CronCheckinLate`) when a run is late or fails. In Laravel's scheduler:

```php
use OpsCenter\Runtime\CronCheckin;

$checkin = new CronCheckin();
$checkin->hooks($schedule->command('export:nightly')->dailyAt('03:00'), 'nightly-export');

// anywhere else
$checkin->wrap('cleanup', fn () => $cleaner->run());   // start, then success or fail
```

Only the status, a duration and the exception's class name are sent, never
its message. A check-in never throws and never fails the job. When OpsCenter does not answer, the start ping can delay the job by at most 10 s (the request timeout). Endpoint:
`CRON_CHECKIN_ENDPOINT`, else derived from `HEARTBEAT_ENDPOINT`; token
`HEARTBEAT_TOKEN`.

## Framework-free

```php
\OpsCenter\Runtime\Bootstrap::run();
$heartbeat = new \OpsCenter\Runtime\Heartbeat();
$heartbeat->sendOnce();
```

Runtime env is supplied by the platform env file / sealed bundle —
this library never reads credentials from disk config files.

License: Apache-2.0. Tests: `php tests/run.php` (plain harness;
illuminate-dependent checks self-skip without require-dev installs).

## Bootstrap rules (same in Elixir, PHP and Python)

- **Activation:** the boot token (`/run/ops/boot-token`) is the switch. No
  token → no-op. Token but no endpoint (`OPS_CENTER_URL` or
  `/run/ops/endpoint`) → no-op. Token + endpoint → the fetch must succeed.
- **Retries:** 1, 3, 8, 20, 50, 120 s (about 3.5 minutes), then the offline
  fallback (`/var/lib/ops/bundle-fallback`), then an exception. The fallback is
  deleted only after it was applied; a malformed fallback is kept.
- **Transport:** https verifies the certificate; plain http is refused except
  to loopback / private-range IP literals or hosts listed in
  `OPSCENTER_PLAIN_HTTP_HOSTS` (comma-separated). Redirects are never followed.
- **Environment:** every key is set via `putenv`, `$_ENV` and `$_SERVER`, so
  child processes inherit it and debug pages (`phpinfo()`, error pages) can
  show it. Keep `APP_DEBUG=false` in production.

## php-fpm: fetch once per container

PHP shares nothing between requests, so `Bootstrap::run()` in
`bootstrap/app.php` would fetch on every request. Start php-fpm through the
wrapper and let workers inherit the environment:

```sh
vendor/bin/opscenter-runtime-exec php-fpm84 -F -y /opt/app/php-fpm.conf
```

```ini
; php-fpm pool config
clear_env = no
```

(`php-fpm84` is the binary in the OpsCenter guest image.) The wrapper
fetches once and starts php-fpm with the bundle plus
`OPSCENTER_RUNTIME_BOOTSTRAPPED=1`; `Bootstrap::run()` sees the marker and
skips the fetch.
