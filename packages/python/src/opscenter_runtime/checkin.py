"""Cron check-ins (OpsCenter cron kind C).

An app that schedules its own jobs reports each run to
POST <base>/crons/<name>/checkin with {status: start|success|fail,
duration_ms?, error?}.

Endpoint: CRON_CHECKIN_ENDPOINT (a base ending in /crons), else derived from
HEARTBEAT_ENDPOINT (/heartbeat -> /crons). Token: HEARTBEAT_TOKEN (the runtime
capability grant). Never raises and never fails the job.

Only the status, a duration and an error *class* name are sent, never an
error message or job output: those can hold personal data.
"""

import functools
import json
import os
import re
import time
import urllib.parse

from .transport import urllib_transport

_STATUSES = {"start", "success", "fail"}
_CLASS = re.compile(r"\A[A-Za-z0-9_.:-]{1,64}\Z")


def checkin_url(name):
    base = os.environ.get("CRON_CHECKIN_ENDPOINT")
    if not base:
        hb = os.environ.get("HEARTBEAT_ENDPOINT")
        if not hb or not hb.endswith("/heartbeat"):
            return None
        base = hb[: -len("/heartbeat")] + "/crons"
    return "%s/%s/checkin" % (base.rstrip("/"), urllib.parse.quote(name, safe=""))


def error_class(error):
    if error is None:
        return None
    name = error if isinstance(error, str) else type(error).__name__
    return name if _CLASS.match(name) else None


def checkin(name, status, duration_ms=None, error=None, transport=None):
    url = checkin_url(name)
    token = os.environ.get("HEARTBEAT_TOKEN")
    if not url or not token or status not in _STATUSES:
        return False

    body = {"status": status}
    if isinstance(duration_ms, int) and duration_ms >= 0:
        body["duration_ms"] = duration_ms
    cls = error_class(error)
    if cls:
        body["error"] = cls

    try:
        code, _ = (transport or urllib_transport)(
            url,
            {"Authorization": "Bearer " + token, "Content-Type": "application/json"},
            json.dumps(body).encode(),
        )
        return 200 <= code < 300
    except Exception:
        return False


class with_checkin:
    """Context manager and decorator: start, then success or fail.

    The job's own exception propagates after the fail check-in.
    """

    def __init__(self, name, transport=None):
        self.name = name
        self.transport = transport
        self._started = None

    def __enter__(self):
        checkin(self.name, "start", transport=self.transport)
        self._started = time.monotonic()
        return self

    def __exit__(self, exc_type, exc, tb):
        elapsed = int((time.monotonic() - self._started) * 1000)
        if exc_type is None:
            checkin(self.name, "success", duration_ms=elapsed, transport=self.transport)
        else:
            checkin(self.name, "fail", duration_ms=elapsed, error=exc, transport=self.transport)
        return False

    def __call__(self, fn):
        @functools.wraps(fn)
        def wrapper(*args, **kwargs):
            with with_checkin(self.name, transport=self.transport):
                return fn(*args, **kwargs)

        return wrapper
