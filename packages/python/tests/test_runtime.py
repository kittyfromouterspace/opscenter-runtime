"""unittest suite: bootstrap fallback semantics, heartbeat payload,
metrics schema, Flask extension health + election-safety."""

import json
import os
import tempfile
import unittest
from unittest import mock

from opscenter_runtime import Bootstrap, HeartbeatSender, MetricsPusher, normalize_metrics
from opscenter_runtime.metrics import derive_endpoint


def fake_transport(status=200, body=None, capture=None):
    def _t(url, headers, payload):
        if capture is not None:
            capture.append((url, headers, payload))
        return status, (body if body is not None else b"{}")

    return _t


class BootstrapTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.token = os.path.join(self.dir, "token")
        self.endpoint = os.path.join(self.dir, "endpoint")
        self.fallback = os.path.join(self.dir, "fallback")
        self._env = mock.patch.dict(os.environ, {}, clear=False)
        self._env.start()
        os.environ.pop("OPS_CENTER_URL", None)

    def tearDown(self):
        self._env.stop()

    def _boot(self, transport, attempts=2):
        return Bootstrap(
            transport=transport,
            token_path=self.token,
            endpoint_path=self.endpoint,
            fallback_path=self.fallback,
            attempts=attempts,
            sleep=lambda _s: None,
        )

    def test_inactive_without_url(self):
        self.assertIsNone(self._boot(fake_transport()).apply())

    def test_fetch_applies_and_deletes_stale_fallback(self):
        with open(self.token, "w") as fh:
            fh.write("tok123\n")
        with open(self.fallback, "w") as fh:
            json.dump({"bundle": {"STALE": "1"}}, fh)
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        captured = []
        transport = fake_transport(
            200,
            json.dumps({"bundle": {"APP_KEY": "base64:x", "DB_PASSWORD": "pw"}}).encode(),
            captured,
        )
        applied = self._boot(transport).apply()
        self.assertEqual(applied, {"APP_KEY": "base64:x", "DB_PASSWORD": "pw"})
        self.assertEqual(os.environ["DB_PASSWORD"], "pw")
        self.assertFalse(os.path.exists(self.fallback))
        self.assertEqual(captured[0][0], "https://ops.example.org/api/internal/secrets/bundle")
        self.assertEqual(captured[0][1]["Authorization"], "Bearer tok123")

    def test_fallback_when_fetch_fails(self):
        with open(self.token, "w") as fh:
            fh.write("tok")
        with open(self.fallback, "w") as fh:
            json.dump({"bundle": {"FB": "1"}}, fh)
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        applied = self._boot(fake_transport(500, b"err")).apply()
        self.assertEqual(applied, {"FB": "1"})
        self.assertFalse(os.path.exists(self.fallback))

    def test_fail_closed_without_fallback(self):
        with open(self.token, "w") as fh:
            fh.write("tok")
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        with self.assertRaises(RuntimeError):
            self._boot(fake_transport(503, b"down"), attempts=1).apply()


class HeartbeatTest(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(
            os.environ,
            {
                "HEARTBEAT_PROJECT_SLUG": "demo",
                "SERVER_NAME": "compute1",
                "VM_NAME": "demo-abc",
            },
            clear=False,
        )
        self._env.start()

    def tearDown(self):
        self._env.stop()

    def test_payload_identity_and_no_drain_safe_when_not_draining(self):
        sender = HeartbeatSender(transport=fake_transport())
        payload = sender.build_payload()
        self.assertEqual(payload["project_slug"], "demo")
        self.assertEqual(payload["placement_name"], "default")
        self.assertNotIn("drain_safe", payload)
        self.assertNotIn("migrations_pending", payload)

    def test_draining_with_probes(self):
        sender = HeartbeatSender(
            transport=fake_transport(),
            migrations_pending=lambda: 4,
            draining=lambda: True,
            drain_safe=lambda: True,
        )
        payload = sender.build_payload()
        self.assertEqual(payload["migrations_pending"], 4)
        self.assertTrue(payload["drain_safe"])

    def test_broken_probe_is_fail_soft(self):
        def boom():
            raise ValueError("nope")

        sender = HeartbeatSender(transport=fake_transport(), migrations_pending=boom)
        self.assertNotIn("migrations_pending", sender.build_payload())


class MetricsTest(unittest.TestCase):
    def test_normalize_drops_invalid_rows(self):
        rows = normalize_metrics(
            [
                {"name": "q", "kind": "gauge", "value": 7, "labels": {"x": 1}},
                {"name": "bad"},
                "junk",
                {"name": "mrr", "kind": "gauge", "value": "12", "unit": "cents"},
            ]
        )
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["labels"], {"x": "1"})
        self.assertEqual(rows[1]["value"], 12.0)

    def test_endpoint_derivation(self):
        self.assertEqual(
            derive_endpoint("https://ops.example.org/api/internal/heartbeat"),
            "https://ops.example.org/api/internal/metrics",
        )
        self.assertIsNone(derive_endpoint("https://other.example.org/custom"))


try:
    import flask  # noqa: F401

    HAS_FLASK = True
except ImportError:
    HAS_FLASK = False


@unittest.skipUnless(HAS_FLASK, "flask not installed")
class FlaskExtTest(unittest.TestCase):
    def test_health_route_and_single_init(self):
        from flask import Flask

        from opscenter_runtime.flask_ext import OpsCenterRuntime

        app = Flask(__name__)
        ext = OpsCenterRuntime(app, transport=fake_transport())

        client = app.test_client()
        resp = client.get("/health")
        self.assertEqual(resp.status_code, 200)
        self.assertEqual(resp.get_json()["status"], "ok")

        # Second init_app returns the existing state (no double routes).
        again = ext.init_app(app)
        self.assertIs(again, app.extensions["opscenter_runtime"])

        sender = app.extensions["opscenter_runtime"].get("sender")
        if sender is not None:
            sender.stop()
        pusher = app.extensions["opscenter_runtime"].get("pusher")
        if pusher is not None:
            pusher.stop()


if __name__ == "__main__":
    unittest.main()
