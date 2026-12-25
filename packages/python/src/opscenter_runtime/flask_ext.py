"""Flask extension: bootstrap + /health + heartbeat/metrics threads.

Usage:

    from flask import Flask
    from opscenter_runtime.flask_ext import OpsCenterRuntime

    app = Flask(__name__)
    OpsCenterRuntime(app)          # or opscenter_runtime.init_app(app)

Election: gunicorn runs one process per worker; only the worker holding
an exclusive flock on the lockfile runs the heartbeat/metrics threads (the
others still serve /health). The kernel releases the lock when that worker
exits, and the other workers retry every ELECTION_RETRY_SECONDS, so a
recycled worker does not silence heartbeats.

Secrets: run the server under `python -m opscenter_runtime.entrypoint --
gunicorn app:app` to fetch the bundle once for all workers; without it each
worker fetches on its own.
"""

import logging
import os
import threading

from flask import Blueprint, jsonify

from .bootstrap import Bootstrap
from . import stage
from .election import Election
from .heartbeat import HeartbeatSender
from .metrics import MetricsPusher

_LOCK_PATH = "/tmp/opscenter-runtime.lock"
ELECTION_RETRY_SECONDS = 30

log = logging.getLogger("opscenter_runtime")


class OpsCenterRuntime:
    def __init__(self, app=None, transport=None, **bootstrap_kwargs):
        self._transport = transport
        self._bootstrap_kwargs = bootstrap_kwargs
        self._heartbeat = None
        self._metrics = None
        if app is not None:
            self.init_app(app)

    def init_app(self, app, transport=None):
        if "opscenter_runtime" in app.extensions:
            return app.extensions["opscenter_runtime"]

        state = {
            "in_flight": [0],
            "lock": threading.Lock(),
            "collectors": [],
            "sender": None,
            "pusher": None,
        }
        app.extensions["opscenter_runtime"] = state

        # Fail-closed when managed (raises); no-op when inactive.
        Bootstrap(transport or self._transport, **self._bootstrap_kwargs).apply()

        blueprint = Blueprint("opscenter_runtime", __name__)

        @blueprint.get("/health")
        def health():
            return jsonify(
                status="ok",
                project=os.environ.get("HEARTBEAT_PROJECT_SLUG"),
                server=os.environ.get("SERVER_NAME"),
            )

        app.register_blueprint(blueprint)

        # B-26: the TEST banner and "[TEST] " title on every HTML page of a
        # test site (OPS_CENTER_STAGE not "production").
        @app.after_request
        def _opscenter_stage(response):
            return stage.rewrite_flask_response(response)

        @app.before_request
        def _opscenter_incr():
            with state["lock"]:
                state["in_flight"][0] += 1

        @app.teardown_request
        def _opscenter_decr(_exc=None):
            with state["lock"]:
                state["in_flight"][0] = max(0, state["in_flight"][0] - 1)

        def _start_threads():
            def _drain_safe():
                with state["lock"]:
                    return state["in_flight"][0] == 0

            sender = HeartbeatSender(transport=transport or self._transport, drain_safe=_drain_safe)
            pusher = MetricsPusher(transport=transport or self._transport)
            for collector in state["collectors"]:
                pusher.register_collector(collector)
            sender.start()
            pusher.start()
            state["sender"] = sender
            state["pusher"] = pusher

        election = Election(_LOCK_PATH)
        state["election"] = election
        if self._try_elect(election):
            _start_threads()
        else:
            def _retry():
                while not self._try_elect(election):
                    threading.Event().wait(ELECTION_RETRY_SECONDS)
                _start_threads()

            threading.Thread(target=_retry, name="opscenter-election", daemon=True).start()

        return state

    def register_collector(self, app, fn):
        """Register a metrics collector callable on an initialized app."""
        state = app.extensions["opscenter_runtime"]
        state["collectors"].append(fn)
        if state.get("pusher") is not None:
            state["pusher"].register_collector(fn)
        return fn

    def collector(self, app):
        def decorator(fn):
            self.register_collector(app, fn)
            return fn

        return decorator

    def _try_elect(self, election):
        try:
            return election.try_acquire()
        except OSError as e:
            # Lockfile unusable: heartbeat from every worker rather than none
            # (duplicate beats are harmless; a silent node is marked dead).
            log.warning("opscenter_runtime: election lock unavailable (%s); this worker will heartbeat", e)
            return True
