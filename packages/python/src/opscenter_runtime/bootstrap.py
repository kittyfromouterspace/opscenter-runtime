"""Boot-time secret bundle bootstrap — same rules as the Elixir library
(`OpsCenter.Runtime.Secrets`) and the PHP package.

Activation: the boot token is the switch.
  * no readable, non-empty /run/ops/boot-token -> silent no-op (None)
  * token present but no endpoint (OPS_CENTER_URL env or /run/ops/endpoint)
    -> no-op (None)
  * token + endpoint -> fetch MUST succeed: retry ladder (1, 3, 8, 20, 50,
    120 s ≈ 3.5 min, long enough to ride out a control-plane swap), then the
    one-shot offline fallback (/var/lib/ops/bundle-fallback), then
    RuntimeError (fail closed).

Fallback: applied only after the whole ladder failed; deleted only after a
successful apply. A malformed fallback is kept (for the next boot and for
inspection). A live success deletes any stale fallback unread.

Fetch once per container: on success the process environment gets
OPSCENTER_RUNTIME_BOOTSTRAPPED=1. A process that starts with that marker
(e.g. gunicorn workers exec'd by `python -m opscenter_runtime.entrypoint --
gunicorn app:app`) skips the fetch and returns {} — the bundle is already in
its environment. Without the entrypoint, each worker process fetches on its
own once (the marker also stops repeat fetches within one process).
"""

import json
import os
import time

from .transport import InsecureURLError, check_url, urllib_transport

DEFAULT_TOKEN_PATH = "/run/ops/boot-token"
DEFAULT_ENDPOINT_PATH = "/run/ops/endpoint"
DEFAULT_FALLBACK_PATH = "/var/lib/ops/bundle-fallback"
DEFAULT_RETRY_DELAYS = [1, 3, 8, 20, 50, 120]
BOOTSTRAPPED_ENV = "OPSCENTER_RUNTIME_BOOTSTRAPPED"



class Bootstrap:
    def __init__(
        self,
        transport=None,
        token_path=DEFAULT_TOKEN_PATH,
        endpoint_path=DEFAULT_ENDPOINT_PATH,
        fallback_path=DEFAULT_FALLBACK_PATH,
        delays=None,
        sleep=time.sleep,
        attempts=None,
    ):
        self._transport = transport or urllib_transport
        self._token_path = token_path
        self._endpoint_path = endpoint_path
        self._fallback_path = fallback_path
        if delays is None:
            # `attempts` is the pre-1.1 knob: N attempts = the first N-1 delays.
            delays = DEFAULT_RETRY_DELAYS if attempts is None else DEFAULT_RETRY_DELAYS[: max(attempts - 1, 0)]
        self._delays = list(delays)
        self._sleep = sleep

    def apply(self):
        """Apply the bundle into os.environ.

        Returns the bundle dict, {} when a parent process already applied it,
        or None when bootstrap is inactive (no token / no endpoint).
        """
        token = self._read_token()
        if not token:
            return None
        url = self._discover_url()
        if url is None:
            return None

        if os.environ.get(BOOTSTRAPPED_ENV) == "1":
            return {}

        endpoint = url.rstrip("/") + "/api/internal/secrets/bundle"
        try:
            check_url(endpoint)
        except InsecureURLError as e:
            raise RuntimeError(f"OpsCenter bootstrap: {e} — refusing to boot") from e

        bundle = self._fetch(endpoint, token)
        if bundle is None:
            bundle = self._read_fallback()
            if bundle is None:
                raise RuntimeError(
                    "OpsCenter bootstrap: bundle fetch failed and no usable fallback at "
                    f"{self._fallback_path} — refusing to boot"
                )

        self._apply_env(bundle)
        # Live success: the stale fallback goes unread. Fallback path: it is
        # deleted only now, after a successful apply (one-shot).
        self._delete_fallback()
        os.environ[BOOTSTRAPPED_ENV] = "1"
        return bundle

    def _read_token(self):
        try:
            with open(self._token_path) as fh:
                return fh.read().strip()
        except OSError:
            return ""

    def _discover_url(self):
        env = os.environ.get("OPS_CENTER_URL")
        if env:
            return env
        try:
            with open(self._endpoint_path) as fh:
                content = fh.read().strip()
            return content or None
        except OSError:
            return None

    def _fetch(self, endpoint, token):
        headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
        attempts = [None] + self._delays
        for i, delay in enumerate(attempts):
            if delay is not None:
                self._sleep(delay)
            try:
                status, body = self._transport(endpoint, headers, b"{}")
                if 200 <= status < 300:
                    bundle = json.loads(body).get("bundle")
                    if isinstance(bundle, dict):
                        return bundle
            except InsecureURLError:
                raise
            except Exception:
                pass
        return None

    def _read_fallback(self):
        """Valid bundle dict or None. Never deletes (a bad file is kept)."""
        try:
            with open(self._fallback_path) as fh:
                decoded = json.load(fh)
        except (OSError, ValueError):
            return None
        bundle = decoded.get("bundle") if isinstance(decoded, dict) else None
        return bundle if isinstance(bundle, dict) and bundle else None

    def _apply_env(self, bundle):
        for key, value in bundle.items():
            os.environ[str(key)] = str(value)

    def _delete_fallback(self):
        try:
            os.unlink(self._fallback_path)
        except OSError:
            pass
