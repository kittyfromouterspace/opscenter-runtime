"""B-26: OPS_CENTER_STAGE becomes a TEST banner, tab title and mail subject."""

import os
import unittest
from unittest import mock

from opscenter_runtime import stage

HTML = '<html><head><title>Shop</title></head><body class="x">hi</body></html>'


class StageTest(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, {}, clear=False)
        self._env.start()
        os.environ.pop("OPS_CENTER_STAGE", None)
        os.environ.pop("OPS_CENTER_TEST_DATA", None)

    def tearDown(self):
        self._env.stop()

    def test_test_unless_production(self):
        self.assertTrue(stage.is_test())
        for value, expected in [("test", True), ("", True), ("staging", True), ("production", False)]:
            os.environ["OPS_CENTER_STAGE"] = value
            self.assertEqual(stage.is_test(), expected, value)

    def test_banner_claims_masked_data_only_when_told(self):
        self.assertEqual(stage.banner_text(), "TEST")
        os.environ["OPS_CENTER_TEST_DATA"] = "masked"
        self.assertEqual(stage.banner_text(), "TEST: dati non reali / not real data")

    def test_inject_banner_and_title_once(self):
        out = stage.inject(HTML)
        self.assertRegex(out, r'<body class="x"><div id="opscenter-stage-banner" role="status"[^>]*>TEST</div>hi')
        self.assertIn("<title>[TEST] Shop</title>", out)
        self.assertEqual(stage.inject(out), out)
        self.assertEqual(stage.inject("partial <div>"), "partial <div>")

    def test_production_changes_nothing(self):
        os.environ["OPS_CENTER_STAGE"] = "production"
        self.assertEqual(stage.inject(HTML), HTML)
        self.assertEqual(stage.subject("Welcome"), "Welcome")

    def test_subject_once(self):
        self.assertEqual(stage.subject("Welcome"), "[TEST] Welcome")
        self.assertEqual(stage.subject("[TEST] Welcome"), "[TEST] Welcome")


try:
    import flask  # noqa: F401

    HAS_FLASK = True
except ImportError:
    HAS_FLASK = False


@unittest.skipUnless(HAS_FLASK, "flask not installed")
class FlaskStageTest(unittest.TestCase):
    def setUp(self):
        self._env = mock.patch.dict(os.environ, {"OPS_CENTER_STAGE": "test"}, clear=False)
        self._env.start()

    def tearDown(self):
        self._env.stop()

    def _app(self):
        from flask import Flask, Response

        from opscenter_runtime.flask_ext import OpsCenterRuntime

        app = Flask(__name__)

        @app.get("/page")
        def page():
            return HTML

        @app.get("/data")
        def data():
            return {"body": "<body>"}

        @app.get("/stream")
        def stream():
            return Response((c for c in ["<body>", "x"]), mimetype="text/html")

        OpsCenterRuntime(app, transport=lambda *_: (200, b"{}"))
        self.addCleanup(self._stop, app)
        return app

    @staticmethod
    def _stop(app):
        for key in ("sender", "pusher"):
            worker = app.extensions["opscenter_runtime"].get(key)
            if worker is not None:
                worker.stop()

    def test_html_pages_get_the_banner_other_responses_do_not(self):
        client = self._app().test_client()
        page = client.get("/page").get_data(as_text=True)
        self.assertIn("opscenter-stage-banner", page)
        self.assertIn("[TEST] Shop", page)
        self.assertNotIn("opscenter-stage-banner", client.get("/data").get_data(as_text=True))
        self.assertEqual(client.get("/stream").get_data(as_text=True), "<body>x")

    def test_production_pages_unchanged(self):
        os.environ["OPS_CENTER_STAGE"] = "production"
        client = self._app().test_client()
        self.assertEqual(client.get("/page").get_data(as_text=True), HTML)


if __name__ == "__main__":
    unittest.main()
