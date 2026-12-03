"""Logs that stay a bounded size over weeks of uptime: the helper's own and each tunnel's ssh's."""
import logging
import os

from shellforged import log_cap
from shellforged.log_cap import CappedStreamHandler, trim_open, trim_path


def lines(count, width=50):
    return b"".join(b"%06d " % i + b"x" * width + b"\n" for i in range(count))


def test_a_log_over_its_cap_keeps_its_last_whole_lines(tmp_path):
    path = tmp_path / "a.log"
    path.write_bytes(lines(1000))
    assert trim_path(path, cap=10_000, keep=1_000)
    kept = path.read_bytes()
    assert len(kept) <= 1_000 and kept.endswith(lines(1000)[-58:])
    assert kept.startswith(b"%06d " % (1000 - len(kept) // 58)), "cut at a line's start"


def test_a_log_under_its_cap_is_left_as_it_is(tmp_path):
    path = tmp_path / "a.log"
    path.write_bytes(lines(10))
    assert not trim_path(path, cap=10_000, keep=1_000)
    assert path.read_bytes() == lines(10)


def test_a_writer_that_appends_goes_on_at_the_new_end(tmp_path):
    """The process writing the log keeps its descriptor: opened to append, its next line follows
    the kept ones rather than landing at its old offset past a hole."""
    path = tmp_path / "a.log"
    writer = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND)
    try:
        os.write(writer, lines(1000))
        trim_path(path, cap=10_000, keep=1_000)
        os.write(writer, b"after\n")
    finally:
        os.close(writer)
    kept = path.read_bytes()
    assert kept.endswith(b"x\nafter\n") and b"\0" not in kept and len(kept) < 1_100


def test_the_helpers_stderr_is_cut_only_when_the_app_opened_it_to_append(tmp_path):
    appended, plain = tmp_path / "appended.log", tmp_path / "plain.log"
    for path, flags in ((appended, os.O_APPEND), (plain, 0)):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | flags)
        try:
            os.write(fd, lines(1000))
            trim_open(fd, cap=10_000, keep=1_000)
        finally:
            os.close(fd)
    assert len(appended.read_bytes()) <= 1_000
    assert plain.read_bytes() == lines(1000), "a writer at its own offset would leave a hole"


def test_the_helpers_log_handler_caps_its_file(tmp_path):
    path = tmp_path / "shellforged.log"
    stream = os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND), "w")
    now = [0.0]
    handler = CappedStreamHandler(cap=10_000, keep=1_000, monotonic=lambda: now[0], check_seconds=60)
    handler.setStream(stream)
    logger = logging.getLogger("shellforged.test_log_cap")
    logger.addHandler(handler)
    logger.propagate = False
    try:
        for i in range(1000):
            logger.warning("line %d %s", i, "x" * 40)
            now[0] += 1
    finally:
        logger.removeHandler(handler)
        stream.close()
    assert path.stat().st_size < 10_000 + 60 * 60, "cut once a minute at most, never far past its cap"
    assert path.read_text().splitlines()[-1].startswith("line 999 ")


def test_a_cut_is_looked_for_at_most_once_a_check_interval(tmp_path, monkeypatch):
    calls = []
    monkeypatch.setattr(log_cap, "trim_open", lambda *a: calls.append(a) or False)
    path = tmp_path / "shellforged.log"
    stream = os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND), "w")
    now = [0.0]
    handler = CappedStreamHandler(monotonic=lambda: now[0], check_seconds=60)
    handler.setStream(stream)
    try:
        for _ in range(100):
            handler.emit(logging.makeLogRecord({"msg": "m"}))
            now[0] += 1
    finally:
        stream.close()
    assert len(calls) == 2
