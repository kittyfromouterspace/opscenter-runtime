# Node package `opscenter-runtime` (packages/node)

## Why

A Node app on OpsCenter (stack `nextjs`, first user: a Next.js + Prisma +
BullMQ app) needs the same runtime contract as the PHP, Python and Elixir
packages:
- sealed-secret bootstrap before the app reads its config;
- `/health`;
- heartbeat;
- metrics;
- logs to the host's rsyslog (the guest runs no syslog daemon).

There's no Node package today.

## Shape

Plain ES modules for Node >= 20, zero dependencies, with hand-written
`index.d.ts` types. There's no build step, so a git install needs nothing but
npm. Same wire contracts and rules as the PHP package:

| Module | Contract (parity with PHP/Python/Elixir) |
|---|---|
| `urlPolicy` | Credentials go only over https, or http to loopback/private IP literals/`OPSCENTER_PLAIN_HTTP_HOSTS`. |
| `bootstrap` | Boot token `/run/ops/boot-token` is the switch; endpoint `OPS_CENTER_URL` or `/run/ops/endpoint`; POST `{url}/api/internal/secrets/bundle`. Retries at 1, 3, 8, 20, 50 and 120 s, then the one-shot fallback `/var/lib/ops/bundle-fallback`, then fail closed. Applies to `process.env` and sets `OPSCENTER_RUNTIME_BOOTSTRAPPED=1`. |
| `runtime` | A probe registry (migrations pending, draining, drain-safe, liveness extras, metric collectors). Probes fail soft. |
| `heartbeat` | Same payload as PHP; `HEARTBEAT_ENDPOINT`/`HEARTBEAT_TOKEN`; a no-op when unset. |
| `metrics` | Schema v1 `{v, collected_at, metrics[]}`; endpoint derived from the heartbeat endpoint. |
| `health` | DB-free liveness body `{status, project, server}`. |
| `syslog` | The host is `SYSLOG_HOST`, else the default gateway from `/proc/net/route`, else 127.0.0.1. Port 514, RFC 3164, local0, one UDP datagram per line, at most 8000 bytes. |

`bin/opscenter-runtime-exec`:
- Node has no `exec`, so this is a thin parent. It bootstraps once, then spawns
  the command with the bundle in its environment, forwards SIGTERM, SIGINT and
  SIGHUP, and exits with the child's code (128+signal when killed).
- Optional flags: `--heartbeat <s>` and `--metrics <s>` loops; `--syslog` copies
  every stdout/stderr line to syslog (stderr as `err`) while still passing it
  through. That gives log shipping without code changes in the app.

Distribution mirrors PHP: a subtree split to the public
`kittyfromouterspace/opscenter-runtime-node`, installed as
`"opscenter-runtime": "github:kittyfromouterspace/opscenter-runtime-node#v1.3.0"`.

## Tests (red first)

`node --test packages/node/test`:
- URL policy cases;
- bootstrap: inactive without a token; applies the bundle; retries, then the
  fallback (deleted after apply, kept when malformed); fail closed; refuses a
  plain-http hostname; skips when already bootstrapped;
- heartbeat and metrics payloads, endpoints and no-op when unset;
- syslog: route table gateway, RFC 3164 line format, truncation;
- exec: the child sees the bundle and the marker, its exit code is passed
  through, SIGTERM is forwarded, and `--syslog` sends lines over UDP to a
  test socket.
