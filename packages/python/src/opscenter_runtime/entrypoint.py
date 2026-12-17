"""Fetch the secret bundle once, then exec the real server with it.

    python -m opscenter_runtime.entrypoint -- gunicorn app:app

Multi-process servers (gunicorn, uwsgi) otherwise make every worker fetch
the bundle on its own, and during a control-plane outage only one of them
could use the one-shot offline fallback. Here the parent bootstraps once and
exec's the server; workers inherit the environment plus
OPSCENTER_RUNTIME_BOOTSTRAPPED=1, so `Bootstrap.apply()` (and the Flask
extension) skip the fetch in them.
"""

import os
import sys

from .bootstrap import Bootstrap


def main(argv=None, bootstrap=None, execvpe=os.execvpe):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "--":
        argv = argv[1:]
    if not argv:
        sys.stderr.write("usage: python -m opscenter_runtime.entrypoint -- <command> [args...]\n")
        raise SystemExit(2)

    (bootstrap or Bootstrap()).apply()
    execvpe(argv[0], argv, os.environ)


if __name__ == "__main__":
    main()
