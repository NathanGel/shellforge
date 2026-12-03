"""Logs that stay a bounded size over weeks of uptime: the helper's own (its stderr, which the app
points at shellforged.log) and each tunnel's ssh stderr. A log over its cap is cut to its last lines
in place, never replaced: the process writing it keeps its descriptor, opened to append, so its next
line lands at the new end."""
from __future__ import annotations

import fcntl
import logging
import os
import stat
import time
from collections.abc import Callable
from pathlib import Path

#: The helper's own log: cut once over this, to its last HELPER_LOG_KEEP bytes.
HELPER_LOG_CAP = 8 << 20
HELPER_LOG_KEEP = 1 << 20
#: How often, at most, the helper's log's size is looked at.
CHECK_SECONDS = 60.0


def trim_path(path: Path | str, cap: int, keep: int, inode: int | None = None) -> bool:
    """Cuts the log at `path` to its last whole lines within `keep` bytes once it is over `cap`; with
    `inode`, only while `path` is still that file. Only for a log whose writers opened it to append,
    which this cannot see: any other writer's next line would land past the cut, at its old offset,
    leaving a hole. The caller knows. Whether it was cut."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_APPEND)
    except OSError:
        return False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size <= cap or (inode is not None and st.st_ino != inode):
            return False
        tail = os.pread(fd, keep, max(0, st.st_size - keep))
        if st.st_size > keep and (first := tail.find(b"\n")) >= 0:
            tail = tail[first + 1:]  # from a line's start, not the middle of one
        os.ftruncate(fd, 0)
        os.write(fd, tail)  # appended: at the new end, which is 0
        return True
    except OSError:
        return False
    finally:
        os.close(fd)


def trim_open(fd: int, cap: int, keep: int) -> bool:
    """`trim_path` for the file open as `fd`, when `fd` was opened to append: the app opens the
    helper's log so. A pipe, a terminal or a file opened otherwise is left alone."""
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size <= cap or not fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_APPEND:
            return False
        path = fcntl.fcntl(fd, fcntl.F_GETPATH, bytes(1024)).split(b"\0", 1)[0]
    except (OSError, AttributeError):  # AttributeError: no F_GETPATH, off macOS
        return False
    return trim_path(os.fsdecode(path), cap, keep, inode=st.st_ino)


class CappedStreamHandler(logging.StreamHandler):  # type: ignore[type-arg]
    """A StreamHandler whose stream, when it is a file opened to append, is cut to its last `keep`
    bytes once over `cap`. Looked at no more than every `check_seconds`."""

    def __init__(self, cap: int = HELPER_LOG_CAP, keep: int = HELPER_LOG_KEEP,
                 monotonic: Callable[[], float] = time.monotonic, check_seconds: float = CHECK_SECONDS):
        super().__init__()
        self.cap, self.keep, self.monotonic, self.check_seconds = cap, keep, monotonic, check_seconds
        self._checked = float("-inf")

    def emit(self, record: logging.LogRecord) -> None:
        super().emit(record)
        if (now := self.monotonic()) - self._checked < self.check_seconds:
            return
        self._checked = now
        try:
            fd = self.stream.fileno()
        except (AttributeError, OSError, ValueError):
            return
        self.flush()
        trim_open(fd, self.cap, self.keep)
