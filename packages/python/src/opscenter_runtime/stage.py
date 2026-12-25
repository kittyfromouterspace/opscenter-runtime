"""B-26: what OPS_CENTER_STAGE means for a page or a mail.

Ops Center sets OPS_CENTER_STAGE to ``production`` for a live or platform
project and ``test`` otherwise. Anything but ``production``, unset included,
counts as test: a forgotten setting then shows a banner on a real site,
which someone notices at once, instead of a test site passing for the real
one.

On a test site every HTML page gets a banner right after ``<body ...>`` and
``[TEST] `` before its title (automatic with ``OpsCenterRuntime(app)``), and
``subject()`` puts ``[TEST] `` before a mail subject.

The banner says ``TEST``, or ``TEST: dati non reali / not real data`` once the
operator sets OPS_CENTER_TEST_DATA=masked after an anonymised copy has
replaced the data. Everything is idempotent and a no-op in production.
"""

import os
import re

BANNER_ID = "opscenter-stage-banner"
PREFIX = "[TEST] "
_STYLE = (
    "position:sticky;top:0;left:0;right:0;z-index:2147483647;margin:0;"
    "padding:6px 12px;background:#9b111e;color:#fff;"
    "font:700 14px/1.4 system-ui,-apple-system,Segoe UI,Roboto,sans-serif;"
    "text-align:center;letter-spacing:.04em;text-transform:none"
)
_BODY = re.compile(r"<body\b[^>]*>", re.IGNORECASE)
_TITLE = re.compile(r"(<title\b[^>]*>)(?!\[TEST\] )", re.IGNORECASE)


def is_test():
    """True unless OPS_CENTER_STAGE is exactly ``production``."""
    return os.environ.get("OPS_CENTER_STAGE") != "production"


def banner_text():
    if os.environ.get("OPS_CENTER_TEST_DATA") == "masked":
        return "TEST: dati non reali / not real data"
    return "TEST"


def banner_html():
    return f'<div id="{BANNER_ID}" role="status" style="{_STYLE}">{banner_text()}</div>'


def inject(html):
    """Banner after ``<body ...>`` and ``[TEST] `` in the title; unchanged in
    production, without ``<body`` or when already injected."""
    if not is_test() or f'id="{BANNER_ID}"' in html or not _BODY.search(html):
        return html
    banner = banner_html()
    html = _BODY.sub(lambda m: m.group(0) + banner, html, count=1)
    return _TITLE.sub(lambda m: m.group(1) + PREFIX, html, count=1)


def subject(text):
    """``[TEST] `` before a mail subject on a test site, once."""
    if is_test() and not text.startswith(PREFIX):
        return PREFIX + text
    return text


def rewrite_flask_response(response):
    """Inject into a complete, unencoded text/html Flask response."""
    if (
        not is_test()
        or response.is_streamed
        or response.direct_passthrough
        or response.headers.get("Content-Encoding")
        or not (response.mimetype or "").startswith("text/html")
    ):
        return response
    html = response.get_data(as_text=True)
    out = inject(html)
    if out is not html:
        response.set_data(out)
    return response
