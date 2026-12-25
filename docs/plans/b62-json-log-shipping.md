# B-62: PHP and Node ship logs as JSON to VictoriaLogs (parity with B-313)

## Problem

Elixir apps post their log lines as JSON to the host's VictoriaLogs
(`/insert/jsonline`). Each line carries `service` (the project), `host`,
`level`, `source`, `component` and `artifact_hash`
(`OpsCenter.Runtime.VictoriaLogsLogger`, B-313).

The PHP `opscenter` log channel and the Node `opscenter-runtime-exec
--syslog` still send RFC 3164 over UDP to the host's rsyslog. VictoriaLogs
stores those lines as `app_name` (the tag) and `hostname` (the VM name),
with no `service`. As a result:

- OpsCenter's agent log tools (`get_vm_logs`, `get_logs(project:)`,
  `list_log_sources`) treat the project as a host program and miss its app
  lines;
- the level comes only from the syslog priority, and there is no
  `artifact_hash` to tie a line to a deploy;
- UDP is fire and forget, so a line the host does not take is lost without
  a trace.

OpsCenter already sets `VICTORIALOGS_URL=http://<bridge gateway>:9428` for
the laravel and nextjs profiles (core `EnvBuilder.profile_core/3`), so no
platform change is needed.

## Contract (same as Elixir)

One JSON object per line, POSTed newline-separated to
`$VICTORIALOGS_URL/insert/jsonline` with `Content-Type:
application/stream+json` and no credentials. Keys with no value are left
out.

| field | value |
|---|---|
| `_msg` | the message (Monolog: the formatted line without the trailing newline) |
| `_time` | ISO 8601 UTC |
| `level` | `debug` `info` `notice` `warning` `error` `critical` `alert` `emergency` |
| `service` | `HEARTBEAT_PROJECT_SLUG`, else `OPSCENTER_APP_NAME`, else `php` / `node` |
| `host` | the VM hostname (its name, `<slug>-<12 hex>`) |
| `source` | `app` |
| `component` | `app` by default; `OPSCENTER_APP_NAME` when set (e.g. a worker); the Node exec wrapper uses `stdout` / `stderr`; the idle line uses `log_shipper` |
| `artifact_hash` | `ARTIFACT_HASH` cut to 12 characters, else the `-<12 hex>` suffix of the hostname |

`service` puts the project slug first, unlike the syslog tag, where
`OPSCENTER_APP_NAME` wins. OpsCenter finds a project's logs by
`service = slug`, so a process-level name goes in `component` and does not
move the project's lines elsewhere.

## Choosing the transport

- `VICTORIALOGS_URL` is set (an http or https URL): JSON.
- Unset or not usable: the existing UDP syslog, unchanged.
- JSON POST fails (connection error, timeout, non-2xx): the same lines go
  out over UDP syslog instead, so an insert outage does not drop them.

## PHP

- `OpsCenter\Runtime\VictoriaLogs`: settings and pure helpers, framework
  free: `ingestUrl()`, `service()`, `component()`, `host()`,
  `artifactHash()`, `entry()`, `level()`.
- `OpsCenter\Runtime\Monolog\VictoriaLogsHandler` (Monolog 3): one POST per
  record, or one per batch for `handleBatch`. Short timeouts (1 s connect,
  2 s total) so a request never waits long on logging. It takes an
  `HttpTransport` (tests inject a `CallableTransport`) and an optional
  fallback handler, a `UdpSyslogHandler`. Errors never reach the app.
- `StreamTransport` gets optional connect and total timeouts (defaults
  unchanged).
- `Syslog::laravelChannel()` (the `opscenter` channel) picks the
  VictoriaLogs handler when `VICTORIALOGS_URL` is usable and the UDP handler
  otherwise. Same channel name, so apps need no change.
- Not in this change: no idle liveness line from PHP (no long-lived process
  of its own). The heartbeat loop could send one later.

## Node

- `src/victorialogs.js`: the same helpers and `createShipper()`. It buffers
  lines and POSTs at 100 lines or every 1 s. The timer is unref'd, so it
  never keeps a process alive. A failed POST hands the lines to the syslog
  fallback. After 5 min with nothing sent it ships one `[log-shipper] idle`
  line, component `log_shipper` (the Elixir Shipper's beat, which keeps
  core's LogShippingSilent rule quiet for an idle app).
  `OPSCENTER_LOG_IDLE_BEAT_MS` sets the interval in ms; `off` turns it off.
- `createLogger()`: JSON when `VICTORIALOGS_URL` is usable, syslog
  otherwise. Both have `send(message, severity)` and `close()`. Exported
  for app code, with types.
- `opscenter-runtime-exec --syslog` uses `createLogger()`, so the flag
  ships JSON when the URL is set. The flag name stays, so apps need no
  change. `--logs` is added as the clearer alias. stdout is `info` and
  stderr `error`, with components `stdout` and `stderr`. On exit the
  wrapper waits up to 2 s for the last flush.

## Tests first

Node (`node --test test/`), in `test/victorialogs.test.js` and
`test/exec.test.js`:
- ingest URL from `VICTORIALOGS_URL` (trailing slash, unset, non-http);
- service and component precedence, artifact hash from env or hostname,
  level names;
- entry shape (nil keys dropped, ISO time);
- batching by size and by timer, one POST with newline-joined JSON and the
  right content type;
- a failed POST goes to the fallback; a thrown error never escapes;
- the idle beat after the interval with nothing shipped, never when
  turned off;
- exec: with `VICTORIALOGS_URL` pointing at a local HTTP server, stdout and
  stderr lines arrive as JSON (`service`, `component`, `level`) and still
  pass through; without it the syslog test still passes.

PHP (`php tests/run.php`):
- the same helper cases;
- `laravelChannel()` picks the VictoriaLogs handler with the URL and the
  UDP handler without;
- the handler POSTs one jsonline body per record and per batch, with the
  right fields and content type;
- a transport failure or a non-2xx status sends the record to the
  fallback; nothing throws;
- end to end with Monolog: a record logged through the channel reaches a
  local HTTP listener.

## Release

Runtime 1.5.0 (CHANGELOG, `mix.exs`, `package.json`), then the PHP split
tag. App bumps (Laravel app staging, Next.js app integration branch) only on
the owner's go.

## Live check after the bumps

- `list_log_sources`: the project appears under `apps` with growing counts,
  and its name no longer appears under `host_units`.
- `get_vm_logs(project: …, filter: 'source:app')` returns app lines with
  `level`, and `artifact_hash` matches the running version.
- The syslog fallback is covered by unit tests only; production is not
  broken on purpose to test it.
