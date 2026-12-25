# opscenter-runtime (Python)

OpsCenter Runtime integration library for Python apps — Flask-first,
with a framework-agnostic core. Parity with the Elixir `ops_center_runtime`
and PHP `ops-center/runtime` libraries: sealed-secret bootstrap,
heartbeat, `/health`, metrics push (wire schema v1).

## Install

```sh
pip install opscenter-runtime[flask]   # or from the workspace: pip install -e packages/python[flask]
```

## Flask

```python
from flask import Flask
from opscenter_runtime.flask_ext import OpsCenterRuntime

app = Flask(__name__)
runtime = OpsCenterRuntime(app)

@runtime.collector(app)
def my_metrics():
    return [{"name": "jobs_pending", "kind": "gauge", "value": 3}]
```

`init_app` bootstraps secrets (fail-closed when managed), serves
`GET /health`, tracks in-flight requests for drain-safety, and starts
heartbeat + metrics threads in exactly one worker process.

## TEST banner (B-26)

With `OpsCenterRuntime(app)`, every HTML page of a test site gets a fixed
banner right after `<body>` and `[TEST] ` before its title (login and error
pages included). For mail, pass subjects through
`opscenter_runtime.stage.subject(subject)`.

The banner says `TEST`, or `TEST: dati non reali / not real data` once
`OPS_CENTER_TEST_DATA=masked` is set (do that only after an anonymised copy
has replaced the data). Test means `OPS_CENTER_STAGE` is anything but
`production`, unset included; Ops Center sets it for every project.

Streamed and already-encoded responses are left alone.

## Framework-free

```python
from opscenter_runtime import Bootstrap, HeartbeatSender, MetricsPusher

Bootstrap().apply()                      # before reading any config
sender = HeartbeatSender(migrations_pending=lambda: pending_count())
sender.start()
MetricsPusher().push_once()
```

License: Apache-2.0.

## Cron check-ins

For a job the app schedules itself (APScheduler, Celery beat), declare a
check-in cron in OpsCenter (`set_cron kind: "checkin"`) and report each run.
OpsCenter alerts (`CronCheckinLate`) when a run is late or fails.

```python
from opscenter_runtime import with_checkin, checkin

@with_checkin("nightly-export")      # start, then success or fail
def nightly_export(): ...

with with_checkin("cleanup"):
    cleanup()

checkin("nightly-export", "success", duration_ms=1200)
```

Only the status, a duration and the exception's class name are sent, never
its message. A check-in never raises and never fails the job. When OpsCenter does not answer, the start ping can delay the job by at most 10 s (the request timeout). Endpoint:
`CRON_CHECKIN_ENDPOINT`, else derived from `HEARTBEAT_ENDPOINT`; token
`HEARTBEAT_TOKEN`.

## Bootstrap rules (same in Elixir, PHP and Python)

- **Activation:** the boot token (`/run/ops/boot-token`) is the switch. No
  token → no-op. Token but no endpoint (`OPS_CENTER_URL` or
  `/run/ops/endpoint`) → no-op. Token + endpoint → the fetch must succeed.
- **Retries:** 1, 3, 8, 20, 50, 120 s (about 3.5 minutes), then the offline
  fallback (`/var/lib/ops/bundle-fallback`), then `RuntimeError`. The fallback
  is deleted only after it was applied; a malformed fallback is kept.
- **Transport:** https verifies the certificate; plain http is refused except
  to loopback / private-range IP literals or hosts listed in
  `OPSCENTER_PLAIN_HTTP_HOSTS` (comma-separated). Redirects are never followed.
- **Environment:** every key goes into `os.environ`, so child processes
  inherit it.

## gunicorn / uwsgi: fetch once per container

Run the server through the entrypoint so the bundle is fetched once and every
worker inherits it (workers see `OPSCENTER_RUNTIME_BOOTSTRAPPED=1` and skip
the fetch):

```sh
python -m opscenter_runtime.entrypoint -- gunicorn app:app
```

Heartbeat election uses an exclusive `flock` on `/tmp/opscenter-runtime.lock`;
if the elected worker is recycled, another worker takes over within 30 s.
