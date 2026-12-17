"""HTTP transport: a callable (url, headers, body_bytes) -> (status, body).

Policy (same as the Elixir `OpsCenter.Runtime.HTTP`):

* https verifies the server certificate (urllib's default context does).
* plain http only to loopback, private-range IP literals, or hosts listed
  in OPSCENTER_PLAIN_HTTP_HOSTS (comma-separated) — every request carries a
  bearer credential.
* redirects are never followed, so a 30x cannot carry the bearer elsewhere;
  the 30x status is returned to the caller.
"""

import ipaddress
import os
import urllib.error
import urllib.parse
import urllib.request


class InsecureURLError(ValueError):
    """Raised for a URL the transport refuses to send a credential to."""


def _plain_http_allowed(host):
    if host == "localhost":
        return True
    allow = [h.strip() for h in os.environ.get("OPSCENTER_PLAIN_HTTP_HOSTS", "").split(",") if h.strip()]
    if host in allow:
        return True
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    return _rfc_private(ip)


def _rfc_private(ip):
    nets = [
        "10.0.0.0/8",
        "172.16.0.0/12",
        "192.168.0.0/16",
        "127.0.0.0/8",
        "169.254.0.0/16",
        "::1/128",
        "fc00::/7",
        "fe80::/10",
    ]
    return any(ip in ipaddress.ip_network(n) for n in nets)


def check_url(url):
    """Raise InsecureURLError unless `url` is acceptable for a bearer request."""
    try:
        parts = urllib.parse.urlsplit(url)
        host = parts.hostname
    except (ValueError, TypeError):
        raise InsecureURLError(f"refusing URL {url!r}")
    if not host:
        raise InsecureURLError(f"refusing URL {url!r}")
    if parts.scheme == "https":
        return
    if parts.scheme == "http" and _plain_http_allowed(host):
        return
    raise InsecureURLError(
        f"refusing to send credentials to {url!r}: use https, or list the host in OPSCENTER_PLAIN_HTTP_HOSTS"
    )


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_opener = urllib.request.build_opener(_NoRedirect)


def urllib_transport(url, headers, body: bytes):
    check_url(url)
    request = urllib.request.Request(url, data=body, method="POST")
    for key, value in headers.items():
        request.add_header(key, value)
    try:
        with _opener.open(request, timeout=10) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
