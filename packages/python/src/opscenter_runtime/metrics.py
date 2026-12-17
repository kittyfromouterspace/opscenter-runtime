"""Metrics push — wire schema v1 parity with the Elixir pusher.

Endpoint: METRICS_ENDPOINT env, else derived from HEARTBEAT_ENDPOINT
(/heartbeat -> /metrics). Token: HEARTBEAT_TOKEN bearer (or
OPS_CENTER_METRICS_TOKEN when set). Unset -> silent no-op.
"""

import json
import os
import resource
import threading

from .transport import urllib_transport


def normalize_metrics(rows):
    out = []
    for row in rows or []:
        if not isinstance(row, dict):
            continue
        name, kind, value = row.get("name"), row.get("kind"), row.get("value")
        if not isinstance(name, str) or not name or not isinstance(kind, str):
            continue
        try:
            numeric = float(value)
        except (TypeError, ValueError):
            continue
        metric = {"name": name, "kind": kind, "value": numeric}
        if isinstance(row.get("labels"), dict):
            metric["labels"] = {str(k): str(v) for k, v in row["labels"].items()}
        if isinstance(row.get("unit"), str):
            metric["unit"] = row["unit"]
        if isinstance(row.get("scope"), str):
            metric["scope"] = row["scope"]
        out.append(metric)
    return out


def derive_endpoint(heartbeat_url):
    if heartbeat_url and heartbeat_url.endswith("/heartbeat"):
        return heartbeat_url[: -len("/heartbeat")] + "/metrics"
    return None


def metrics_endpoint():
    explicit = os.environ.get("METRICS_ENDPOINT")
    if explicit:
        return explicit
    return derive_endpoint(os.environ.get("HEARTBEAT_ENDPOINT"))


def builtin_collectors():
    try:
        rss_kb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return [{"name": "python_rss_bytes", "kind": "gauge", "value": rss_kb * 1024}]
    except Exception:
        return []


class MetricsPusher(threading.Thread):
    def __init__(self, transport=None, interval=60, collectors=()):
        super().__init__(daemon=True, name="opscenter-metrics")
        self._transport = transport or urllib_transport
        self._interval = interval
        self._collectors = list(collectors)
        self._stop = threading.Event()

    def register_collector(self, fn):
        self._collectors.append(fn)

    def collect(self):
        rows = list(builtin_collectors())
        for fn in self._collectors:
            try:
                got = fn()
                if isinstance(got, list):
                    rows.extend(got)
            except Exception:
                pass
        return rows

    def payload(self, rows=None):
        from datetime import datetime, timezone

        return {
            "v": 1,
            "collected_at": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "metrics": normalize_metrics(self.collect() if rows is None else rows),
        }

    def push_once(self) -> bool:
        endpoint = metrics_endpoint()
        token = os.environ.get("OPS_CENTER_METRICS_TOKEN") or os.environ.get("HEFTBEAT_TOKEN") or os.environ.get("HEARTBEAT_TOKEN")
        if not endpoint or not token:
            return False
        try:
            status, _body = self._transport(
                endpoint,
                {"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                json.dumps(self.payload()).encode(),
            )
            return 200 <= status < 300
        except Exception:
            return False

    def run(self):
        while not self._stop.wait(self._interval):
            self.push_once()

    def stop(self):
        self._stop.set()
        self.join(timeout=2)
