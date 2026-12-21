# PHP package: log shipping and an installable repository

## Problem

1. **Logs from Laravel apps get lost.** For the `laravel` stack, OpsCenter
   sets `LOG_CHANNEL=syslog`. Laravel's `syslog` channel writes to the VM's
   *local* syslog, and the guest image runs no syslog daemon, so
   application logs never reach the host's rsyslog (UDP 514 on the bridge)
   or VictoriaLogs. The Elixir package ships UDP syslog to the host itself
   (`OpsCenter.Runtime.SyslogLogger`); the PHP package has no equivalent.
2. **The PHP package cannot be installed.** It is not on Packagist, and it
   lives in `packages/php/` of this monorepo, which has no root
   `composer.json`, so a Composer `vcs` repository pointing here finds
   nothing. Its `composer.json` also hard-codes `"version"`, which makes
   Composer distrust tags in a VCS repository.

## Change

1. `OpsCenter\Runtime\Syslog`: framework-free settings, same rules as the
   Elixir logger:
   - host: `SYSLOG_HOST`, else the default route gateway
     (`/proc/net/route`), else 127.0.0.1;
   - port: `SYSLOG_PORT`, else 514;
   - app name: `OPSCENTER_APP_NAME`, else `HEARTBEAT_PROJECT_SLUG`,
     else `php`;
   - RFC 3164 over UDP, fire and forget.
   `Syslog::laravelChannel()` returns a Laravel `monolog` channel config
   using Monolog's `SyslogUdpHandler`.
2. `RuntimeServiceProvider::register()` defines the channel
   `logging.channels.opscenter` (unless the app defines its own). The
   platform sets `LOG_CHANNEL=opscenter` for the laravel stack (OpsCenter
   core, separate change).
3. Drop the hard-coded `"version"` from `packages/php/composer.json`;
   Composer takes the version from the tag.
4. Publish the package as its own repository,
   `kittyfromouterspace/opscenter-runtime-php`, made with
   `git subtree split --prefix packages/php` at each runtime release and
   tagged (signed) with the same version. Apps install it with a Composer
   `vcs` repository. The monorepo stays the source; the split repo is
   never edited directly.
5. Version 1.1.1.

## Tests

`packages/php/tests/run.php`:
- host/port/app-name precedence, gateway parsing from a route table;
- the channel config shape (driver, handler, host, port, ident, RFC 3164);
- with Monolog installed: a record logged through the channel arrives on a
  local UDP socket as `<pri>… <app>[pid]: …`.

## Out of scope

Structured JSON shipping to VictoriaLogs (the Elixir `VictoriaLogsLogger`
equivalent).
