# opscenter-runtime (Node)

Makes a Node app runnable and observable by OpsCenter:
- sealed-secret bootstrap;
- `/health`;
- heartbeat;
- metrics;
- log shipping to the host's syslog (and from there to VictoriaLogs).

It follows the same wire contracts as the Elixir, PHP and Python packages in
[opscenter-runtime](https://github.com/kittyfromouterspace/opscenter-runtime).

Plain ES modules, Node >= 20, no dependencies, types included.

## Install

The package isn't on npm. Install it from its split repository at a signed tag:

```json
"dependencies": {
  "opscenter-runtime": "github:kittyfromouterspace/opscenter-runtime-node#v1.6.0"
}
```

## Run the server through `opscenter-runtime-exec`

```sh
opscenter-runtime-exec --logs --heartbeat 60 --metrics 60 -- node server.js
```

It does the following:

1. Fetches the secret bundle once, before the app starts. The boot token
   `/run/ops/boot-token` is the switch: without it the command just runs
   (local development).
2. Starts the command with the bundle and `OPSCENTER_RUNTIME_BOOTSTRAPPED=1`
   in its environment.
3. Forwards SIGTERM, SIGINT and SIGHUP, and exits with the child's code.
4. With `--logs` (older name `--syslog`), copies every stdout/stderr line
   to the host's log store and still passes it through. With
   `VICTORIALOGS_URL` set (OpsCenter sets it) the lines go as JSON to
   VictoriaLogs (see [Logs](#logs)), component `stdout` / `stderr`, stderr
   as `error`; otherwise as UDP syslog. The last lines are flushed on exit
   (at most 2 s).
5. With `--heartbeat` and `--metrics`, reports every N seconds.

If the bundle can't be fetched and there's no usable fallback, it exits 1
without starting the command (fail closed).

For a Next.js standalone build: `-- node .next/standalone/server.js`. Run a
worker (BullMQ, …) the same way, without `--heartbeat`, so only one process
per VM reports.

## In code

```js
import { bootstrap, health, runtime, sendHeartbeat, pushMetrics, createLogger } from 'opscenter-runtime';

await bootstrap(); // no-op without a boot token, or when the exec wrapper already ran

// Next.js route handler (app/api/health/route.ts)
export function GET() {
  const { status, body } = health();
  return Response.json(body, { status });
}

runtime.registerMigrationsPending(() => pendingCount); // optional probes
runtime.registerCollector(() => [{ name: 'jobs_waiting', kind: 'gauge', value: waiting }]);

const log = createLogger();
log.send('payment captured', 'info');
```

## Logs

`createLogger()` (and `opscenter-runtime-exec --logs`) ship like the Elixir
runtime (B-313): newline-separated JSON POSTed to
`$VICTORIALOGS_URL/insert/jsonline`, batched (100 lines or 1 s), never
throwing, never keeping the process alive. Each line carries:

| field | value |
|---|---|
| `_msg`, `_time`, `level` | the line, ISO time, `debug` … `emergency` |
| `service` | `HEARTBEAT_PROJECT_SLUG`, else `OPSCENTER_APP_NAME`, else `node` |
| `host` | the VM hostname |
| `source` | `app` |
| `component` | `OPSCENTER_APP_NAME`, else `app`; the exec wrapper uses `stdout` / `stderr` |
| `artifact_hash` | `ARTIFACT_HASH` (12 chars), else the hostname's `-<12 hex>` |
| `environment` | `OPS_CENTER_ENVIRONMENT` (`test` / `live`), left out when unset (B-64) |
| `env_pair` | `OPS_CENTER_ENV_PAIR` (the live project's slug of a test/live pair), left out when unset |

A POST that fails (error, timeout, non-2xx) sends its lines as UDP syslog
instead. After 5 minutes with nothing shipped, one `[log-shipper] idle` line
(component `log_shipper`) tells OpsCenter the path is alive. Without
`VICTORIALOGS_URL` everything goes as UDP syslog (`createSyslog()`, RFC 3164,
facility local0), as before.

## Cron check-ins

For a job the app schedules itself (a queue's repeatable job, `node-cron`),
declare a check-in cron in OpsCenter (`set_cron kind: "checkin"`) and report
each run. OpsCenter alerts (`CronCheckinLate`) when a run is late or fails.

```js
import { withCronCheckin, cronCheckin } from 'opscenter-runtime';

await withCronCheckin('nightly-export', () => exportAll());   // start, then success or fail
await cronCheckin('nightly-export', 'success', { durationMs: 1200 });
```

Only the status, a duration and the error's class name are sent, never its
message. A thrown string, number or `null` sends no class at all. A check-in never throws and never fails the job. When OpsCenter does not answer, the start ping can delay the job by at most 10 s (the request timeout). Endpoint:
`CRON_CHECKIN_ENDPOINT`, else derived from `HEARTBEAT_ENDPOINT`; token
`HEARTBEAT_TOKEN`.

## TEST banner (B-26)

In the Next.js root layout:

```jsx
import { stageBannerProps, stageTitle } from 'opscenter-runtime';
import { connection } from 'next/server';

export async function generateMetadata() {
  await connection();               // read the stage per request, not at build
  return { title: stageTitle('Shop') };
}

export default async function RootLayout({ children }) {
  await connection();
  const banner = stageBannerProps();
  return (
    <html lang="it">
      <body>{banner && <div {...banner} />}{children}</body>
    </html>
  );
}
```

**Read the stage at request time.** The build runs without
`OPS_CENTER_STAGE`, which counts as test: a layout rendered statically at
build would carry the TEST banner into production. `await connection()` (or
`export const dynamic = 'force-dynamic'`) makes the layout read the stage of
the running app.

Mail with nodemailer: `transporter.use('compile', stageMailPlugin)`. For raw
HTML there is `stageInject(html)`, for other mail `stageSubject(subject)`.

The banner says `TEST`, or `TEST: dati non reali / not real data` once
`OPS_CENTER_TEST_DATA=masked` is set (do that only after an anonymised copy
has replaced the data). Test means `OPS_CENTER_STAGE` is anything but
`production`, unset included; Ops Center sets it for every project.

## Environment

| Variable | Meaning |
|---|---|
| `OPS_CENTER_URL` | Control-plane URL. Otherwise `/run/ops/endpoint` is read. |
| `HEARTBEAT_ENDPOINT`, `HEARTBEAT_TOKEN`, `HEARTBEAT_PROJECT_SLUG` | Set by OpsCenter. Heartbeat and metrics are no-ops when unset. |
| `METRICS_ENDPOINT`, `OPS_CENTER_METRICS_TOKEN` | Optional overrides. |
| `VICTORIALOGS_URL` | Set by OpsCenter. Logs go there as JSON; unset means UDP syslog. |
| `OPSCENTER_LOG_IDLE_BEAT_MS` | Idle line interval in ms (default 300000); `off` turns it off. |
| `SYSLOG_HOST`, `SYSLOG_PORT` | Syslog (unset URL and fallback). Default: the VM's default gateway, port 514. |
| `OPSCENTER_APP_NAME` | Syslog app name (default: the project slug) and the JSON `component`. |
| `OPSCENTER_PLAIN_HTTP_HOSTS` | Hostnames allowed over plain http. By default only https, loopback and private IP literals receive credentials. |

## Development

```sh
npm test   # node --test test/
```

## Quality gate

`opscenter-quality` runs the OpsCenter quality gate for PHP and Node repos —
same steps, logs, report and commit status as the Elixir gate. See
`docs/quality-gate.md` in the repository root.
