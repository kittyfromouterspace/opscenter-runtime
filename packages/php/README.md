# ops-center/runtime (PHP)

OpsCenter Runtime integration library for PHP/Laravel apps — parity
with the Elixir `ops_center_runtime` and Python `opscenter-runtime`:
sealed-secret bootstrap, heartbeat, `/health`, metrics (schema v1).

## Install

```sh
composer require ops-center/runtime
```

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

3. Guest supervisor (see the ops-center shim examples): run
   `php artisan opscenter:heartbeat --interval=60` and
   `opscenter:metrics --interval=60` as long-lived processes.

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
vendor/bin/opscenter-runtime-exec php-fpm -F
```

```ini
; php-fpm pool config
clear_env = no
```

The wrapper fetches once and starts php-fpm with the bundle plus
`OPSCENTER_RUNTIME_BOOTSTRAPPED=1`; `Bootstrap::run()` sees the marker and
skips the fetch.
