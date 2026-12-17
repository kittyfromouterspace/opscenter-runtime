"""Heartbeat sender — parity with the Elixir HeartbeatSender payload.

project_slug/server_name/vm_name/placement_name/health always;
migrations_pending when a probe is registered; draining always,
drain_safe only while draining; liveness extras merged last.
observed_version/config_hash are NOT sent (the host pump owns them).
All probes are fail-soft: exceptions degrade to "unknown".
"""

import json
import os
import socket
import threading

from .transport import urllib_transport


def _probe(fn):
    if fn is None:
        return None
    try:
        return fn()
    except Exception:
        return None


class HeartbeatSender(threading.Thread):
    def __init__(
        self,
        transport=None,
        interval=60,
        migrations_pending=None,
        drain_safe=None,
        draining=None,
        liveness=None,
        health=None,
    ):
        super().__init__(daemon=True, name="opscenter-heartbeat")
        self._transport = transport or urllib_transport
        self._interval = interval
        self._migrations_pending = migrations_pending
        self._drain_safe = drain_safe
        self._draining = draining
        self._liveness = liveness
        self._health = health
        self._stop = threading.Event()

    def build_payload(self):
        draining = bool(_probe(self._draining) or False)
        payload = {
            "project_slug": os.environ.get("HEARTBEAT_PROJECT_SLUG"),
            "server_name": os.environ.get("SERVER_NAME") or socket.gethostname(),
            "vm_name": os.environ.get("VM_NAME") or socket.gethostname(),
            "placement_name": os.environ.get("PLACEMENT_NAME") or "default",
            "health": _probe(self._health) or "ok",
            "draining": draining,
        }
        pending = _probe(self._migrations_pending)
        if isinstance(pending, int):
            payload["migrations_pending"] = pending
        if draining:
            payload["drain_safe"] = bool(_probe(self._drain_safe) or False)
        extra = _probe(self._liveness)
        if isinstance(extra, dict):
            payload.update(extra)
        return payload

    def send_once(self) -> bool:
        endpoint = os.environ.get("HEARTBEAT_ENDPOINT")
        token = os.environ.get("HEARTBEAT_TOKEN")
        if not endpoint or not token:
            return False
        try:
            status, _body = self._transport(
                endpoint,
                {"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                json.dumps(self.build_payload()).encode(),
            )
            return 200 <= status < 300
        except Exception:
            return False

    def run(self):
        while not self._stop.wait(self._interval):
            self.send_once()

    def stop(self):
        self._stop.set()
        self.join(timeout=2)
