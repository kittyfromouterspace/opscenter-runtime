# B-42: cron check-in helpers

OpsCenter core gains cron check-ins (kind C, see the core repo's
`docs/plans/b42-cron-checkins.md`): an app that schedules its own jobs
reports each run to `POST /api/internal/crons/<name>/checkin` with
`{"status": "start" | "success" | "fail", "duration_ms"?, "error"?}`.

## Helpers (same shape in every package)

- **Endpoint**: `CRON_CHECKIN_ENDPOINT` (a base URL ending in `/crons`)
  when set, else derived from `HEARTBEAT_ENDPOINT` (`/heartbeat` →
  `/crons`). The cron name is URL-encoded into the path.
- **Token**: `HEARTBEAT_TOKEN` (the runtime capability grant EnvBuilder
  already delivers). No new env var, so no restart wave.
- **Never throws, never blocks the job**: a missing endpoint or token, a
  transport error or a non-2xx answer returns false. Same transport and
  URL policy as metrics (https verified; plain http only to private
  addresses; no redirects).
- **No content**: only status, duration and an error *class* (the
  exception's class name, if it matches `[A-Za-z0-9_.:-]{1,64}`) are sent,
  never messages or output (GDPR).

| Package | API |
|---|---|
| Node | `checkin(name, status, {durationMs, error})`, `withCheckin(name, fn)` |
| Python | `checkin(name, status, duration_ms=None, error=None)`, `with_checkin(name)` (context manager and decorator) |
| PHP | `CronCheckin::ping($name, $status, ?$durationMs, ?$error)`, `CronCheckin::wrap($name, $job)`, `CronCheckin::hooks($event, $name)` for Laravel's scheduler (`before`/`onSuccess`/`onFailure`) |

## Tests

Each package's own harness: endpoint derivation and override, name
encoding, bearer header, body shape, start/success/fail around a job
(duration measured, the job's own exception rethrown), error class
filtering, no-op without endpoint or token, false on transport error.
