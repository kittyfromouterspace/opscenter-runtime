"""unittest suite: cron check-ins (OpsCenter cron kind C)."""

import json
import os
import unittest
from unittest import mock

import opscenter_runtime
from opscenter_runtime.checkin import checkin, checkin_url, error_class, with_checkin

ENV = {
    "HEARTBEAT_ENDPOINT": "https://ops.example.org/api/internal/heartbeat",
    "HEARTBEAT_TOKEN": "hb-token",
}


def recorder(status=202, raises=None):
    calls = []

    def _t(url, headers, payload):
        calls.append((url, headers, json.loads(payload)))
        if raises:
            raise raises
        return status, b"{}"

    _t.calls = calls
    return _t


class CheckinTest(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, ENV, clear=False)
        self._env.start()
        os.environ.pop("CRON_CHECKIN_ENDPOINT", None)

    def tearDown(self):
        self._env.stop()

    def test_url_derived_and_encoded(self):
        self.assertEqual(checkin_url("nightly-export"), "https://ops.example.org/api/internal/crons/nightly-export/checkin")
        self.assertEqual(checkin_url("a b/c"), "https://ops.example.org/api/internal/crons/a%20b%2Fc/checkin")

    def test_url_override(self):
        os.environ["CRON_CHECKIN_ENDPOINT"] = "http://10.0.0.5:4000/api/internal/crons/"
        self.assertEqual(checkin_url("job"), "http://10.0.0.5:4000/api/internal/crons/job/checkin")

    def test_url_none_without_endpoint(self):
        os.environ.pop("HEARTBEAT_ENDPOINT")
        self.assertIsNone(checkin_url("job"))

    def test_posts_status_duration_class_with_bearer(self):
        t = recorder()
        self.assertTrue(checkin("job", "fail", duration_ms=12, error="TimeoutError", transport=t))
        url, headers, body = t.calls[0]
        self.assertEqual(url, "https://ops.example.org/api/internal/crons/job/checkin")
        self.assertEqual(headers["Authorization"], "Bearer hb-token")
        self.assertEqual(body, {"status": "fail", "duration_ms": 12, "error": "TimeoutError"})

    def test_drops_error_that_is_not_a_class(self):
        t = recorder()
        checkin("job", "fail", error="user jane@example.org broke it", transport=t)
        self.assertEqual(t.calls[0][2], {"status": "fail"})

    def test_noop_without_token_or_bad_status(self):
        t = recorder()
        self.assertFalse(checkin("job", "done", transport=t))
        os.environ.pop("HEARTBEAT_TOKEN")
        self.assertFalse(checkin("job", "success", transport=t))
        self.assertEqual(t.calls, [])

    def test_never_raises(self):
        self.assertFalse(checkin("job", "start", transport=recorder(raises=OSError("refused"))))
        self.assertFalse(checkin("job", "start", transport=recorder(status=403)))

    def test_context_manager_success(self):
        t = recorder()
        with with_checkin("job", transport=t):
            pass
        statuses = [c[2]["status"] for c in t.calls]
        self.assertEqual(statuses, ["start", "success"])
        self.assertIsInstance(t.calls[1][2]["duration_ms"], int)

    def test_failure_reports_class_and_reraises(self):
        t = recorder()

        class ExportError(Exception):
            pass

        with self.assertRaises(ExportError):
            with with_checkin("job", transport=t):
                raise ExportError("row 17: Jane Doe")
        last = t.calls[-1][2]
        self.assertEqual(last["status"], "fail")
        self.assertEqual(last["error"], "ExportError")
        self.assertNotIn("Jane", json.dumps([c[2] for c in t.calls]))

    def test_decorator_returns_result_and_survives_outage(self):
        t = recorder(raises=OSError("down"))

        @with_checkin("job", transport=t)
        def job(x):
            return x * 2

        self.assertEqual(job(21), 42)

    def test_error_class(self):
        self.assertEqual(error_class(ValueError("x")), "ValueError")
        self.assertEqual(error_class("PDOException"), "PDOException")
        self.assertIsNone(error_class("two words"))
        self.assertIsNone(error_class(None))

    def test_exported(self):
        self.assertTrue(callable(opscenter_runtime.checkin))
        self.assertTrue(callable(opscenter_runtime.with_checkin))


if __name__ == "__main__":
    unittest.main()
