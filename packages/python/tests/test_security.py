"""Security / parity tests: activation, retry ladder and fallback semantics
match the Elixir library; transport policy; fetch-once entrypoint; election
lock survives worker recycling."""

import http.server
import json
import os
import tempfile
import threading
import unittest
from unittest import mock

from opscenter_runtime import Bootstrap
from opscenter_runtime.bootstrap import BOOTSTRAPPED_ENV, DEFAULT_RETRY_DELAYS
from opscenter_runtime.transport import InsecureURLError, check_url, urllib_transport


def fake_transport(status=200, body=None, calls=None):
    def _t(url, headers, payload):
        if calls is not None:
            calls.append(url)
        return status, (body if body is not None else b"{}")

    return _t


class BootstrapParityTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.token = os.path.join(self.dir, "token")
        self.endpoint = os.path.join(self.dir, "endpoint")
        self.fallback = os.path.join(self.dir, "fallback")
        self._env = mock.patch.dict(os.environ, {}, clear=False)
        self._env.start()
        os.environ.pop("OPS_CENTER_URL", None)
        os.environ.pop(BOOTSTRAPPED_ENV, None)
        self.slept = []

    def tearDown(self):
        self._env.stop()

    def _boot(self, transport, **kw):
        kw.setdefault("sleep", self.slept.append)
        return Bootstrap(
            transport=transport,
            token_path=self.token,
            endpoint_path=self.endpoint,
            fallback_path=self.fallback,
            **kw,
        )

    def _write(self, path, content):
        with open(path, "w") as fh:
            fh.write(content)

    def test_url_without_token_is_a_noop_not_an_error(self):
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        self.assertIsNone(self._boot(fake_transport()).apply())

    def test_token_without_url_is_a_noop(self):
        self._write(self.token, "tok")
        self.assertIsNone(self._boot(fake_transport()).apply())

    def test_default_retry_ladder_matches_elixir(self):
        self.assertEqual(DEFAULT_RETRY_DELAYS, [1, 3, 8, 20, 50, 120])
        self._write(self.token, "tok")
        self._write(self.fallback, json.dumps({"bundle": {"FB": "1"}}))
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        calls = []
        self._boot(fake_transport(503, b"down", calls)).apply()
        self.assertEqual(self.slept, DEFAULT_RETRY_DELAYS)
        self.assertEqual(len(calls), len(DEFAULT_RETRY_DELAYS) + 1)

    def test_malformed_fallback_is_kept_and_boot_fails_closed(self):
        self._write(self.token, "tok")
        self._write(self.fallback, "{not json")
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        with self.assertRaises(RuntimeError):
            self._boot(fake_transport(503), delays=[]).apply()
        self.assertTrue(os.path.exists(self.fallback))

    def test_valid_fallback_is_deleted_only_after_apply(self):
        self._write(self.token, "tok")
        self._write(self.fallback, json.dumps({"bundle": {"FB": "1"}}))
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        self.assertEqual(self._boot(fake_transport(500), delays=[]).apply(), {"FB": "1"})
        self.assertEqual(os.environ["FB"], "1")
        self.assertFalse(os.path.exists(self.fallback))

    def test_marker_set_by_a_parent_skips_the_fetch(self):
        self._write(self.token, "tok")
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        os.environ[BOOTSTRAPPED_ENV] = "1"
        calls = []
        self.assertEqual(self._boot(fake_transport(200, b"{}", calls)).apply(), {})
        self.assertEqual(calls, [])

    def test_successful_apply_sets_the_marker(self):
        self._write(self.token, "tok")
        os.environ["OPS_CENTER_URL"] = "https://ops.example.org"
        body = json.dumps({"bundle": {"K": "v"}}).encode()
        self._boot(fake_transport(200, body)).apply()
        self.assertEqual(os.environ.get(BOOTSTRAPPED_ENV), "1")

    def test_insecure_url_is_refused_without_contacting_it(self):
        self._write(self.token, "tok")
        os.environ["OPS_CENTER_URL"] = "http://ops.example.org"
        calls = []
        with self.assertRaises(RuntimeError):
            self._boot(fake_transport(200, b"{}", calls), delays=[]).apply()
        self.assertEqual(calls, [])


class EntrypointTest(unittest.TestCase):
    def test_exec_bootstraps_once_then_execs_with_marker(self):
        from opscenter_runtime import entrypoint

        seen = {}

        class FakeBootstrap:
            def apply(self):
                os.environ["FROM_BUNDLE"] = "yes"
                os.environ[BOOTSTRAPPED_ENV] = "1"
                return {"FROM_BUNDLE": "yes"}

        def fake_exec(cmd, args, env):
            seen["cmd"], seen["args"], seen["env"] = cmd, args, dict(env)

        with mock.patch.dict(os.environ, {}, clear=False):
            entrypoint.main(["--", "gunicorn", "app:app"], bootstrap=FakeBootstrap(), execvpe=fake_exec)

        self.assertEqual(seen["cmd"], "gunicorn")
        self.assertEqual(seen["args"], ["gunicorn", "app:app"])
        self.assertEqual(seen["env"]["FROM_BUNDLE"], "yes")
        self.assertEqual(seen["env"][BOOTSTRAPPED_ENV], "1")

    def test_exec_requires_a_command(self):
        from opscenter_runtime import entrypoint

        with self.assertRaises(SystemExit):
            entrypoint.main([], bootstrap=object(), execvpe=lambda *a: None)


class TransportPolicyTest(unittest.TestCase):
    def test_check_url(self):
        for ok in [
            "https://ops.example.org/x",
            "http://127.0.0.1:4000/x",
            "http://localhost/x",
            "http://10.0.0.1/x",
            "http://172.20.0.1/x",
            "http://192.168.1.1/x",
            "http://[::1]/x",
            "http://[fd00::1]/x",
        ]:
            check_url(ok)
        for bad in ["http://ops.example.org/x", "http://203.0.113.5/x", "ftp://10.0.0.1/x", "nonsense"]:
            with self.assertRaises(InsecureURLError, msg=bad):
                check_url(bad)

    def test_allowlisted_plain_http_host(self):
        with mock.patch.dict(os.environ, {"OPSCENTER_PLAIN_HTTP_HOSTS": "ops.bridge.internal, other"}):
            check_url("http://ops.bridge.internal:4000/x")

    def test_redirect_is_not_followed_and_bearer_not_forwarded(self):
        captured = []

        class Target(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                captured.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *a):
                pass

        target = http.server.HTTPServer(("127.0.0.1", 0), Target)
        target_url = f"http://127.0.0.1:{target.server_address[1]}/steal"

        class Redirector(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                self.send_response(307)
                self.send_header("Location", target_url)
                self.end_headers()

            def log_message(self, *a):
                pass

        redirector = http.server.HTTPServer(("127.0.0.1", 0), Redirector)
        for srv in (target, redirector):
            threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            status, _ = urllib_transport(
                f"http://127.0.0.1:{redirector.server_address[1]}/x",
                {"Authorization": "Bearer secret"},
                b"{}",
            )
            self.assertEqual(status, 307)
            self.assertEqual(captured, [])
        finally:
            target.shutdown()
            redirector.shutdown()


class ElectionTest(unittest.TestCase):
    def test_lock_is_exclusive_and_released_on_close(self):
        from opscenter_runtime.election import Election

        path = os.path.join(tempfile.mkdtemp(), "elect.lock")
        a, b = Election(path), Election(path)
        self.assertTrue(a.try_acquire())
        self.assertFalse(b.try_acquire())
        a.release()  # the elected worker is recycled
        self.assertTrue(b.try_acquire())
        b.release()


if __name__ == "__main__":
    unittest.main()
