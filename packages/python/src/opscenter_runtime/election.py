"""Single-writer election among worker processes (no Flask dependency)."""

import fcntl
import os


class Election:
    """Exclusive, non-blocking flock on `path`, held for the process lifetime."""

    def __init__(self, path):
        self._path = path
        self._fd = None

    def try_acquire(self):
        if self._fd is not None:
            return True
        fd = os.open(self._path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return False
        self._fd = fd
        return True

    def release(self):
        if self._fd is not None:
            os.close(self._fd)
            self._fd = None
