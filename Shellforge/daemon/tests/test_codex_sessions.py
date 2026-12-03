import json
import os
from datetime import datetime, timedelta
from types import SimpleNamespace

import pytest

from shellforged.codex_sessions import LIST_SECONDS, CodexSessionFiles
from shellforged.models import TokenTally


def write_rollout(root, session_id, records, day="2026/09/22"):
    path = root / day / f"rollout-2026-09-22T09-26-25-{session_id}.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(json.dumps(record) if isinstance(record, dict) else record for record in records) + "\n")
    return path


def token_count(total_tokens, context_window):
    return {
        "type": "event_msg",
        "payload": {
            "type": "token_count",
            "info": {
                "last_token_usage": {"total_tokens": total_tokens},
                "model_context_window": context_window,
            },
        },
    }


def meta(thread_id, *, session_id=None, parent=None, spawned_by=None):
    payload = {"id": thread_id, "session_id": session_id or thread_id}
    if parent:
        payload["parent_thread_id"] = parent
    if spawned_by:
        payload["source"] = {"subagent": {"thread_spawn": {"parent_thread_id": spawned_by, "depth": 1}}}
    return {"type": "session_meta", "payload": payload}


def totals(input_tokens, cached, output):
    return {"type": "event_msg", "payload": {"type": "token_count", "info": {"total_token_usage": {
        "input_tokens": input_tokens, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
        "output_tokens": output, "total_tokens": input_tokens + output}}}}


def test_reads_latest_valid_context_for_the_exact_codex_session(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "other-thread", [token_count(99, 100)])
    write_rollout(root, "thread-1", [
        token_count(10, 100),
        token_count(42_600, 100_000),
        "{unfinished",
    ])

    assert CodexSessionFiles(root).context_percent("thread-1") == 43


def test_rejects_unusable_codex_context_numbers_and_clamps_overflow(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "zero-window", [token_count(42, 0)])
    write_rollout(root, "boolean", [token_count(True, 100)])
    write_rollout(root, "overflow", [token_count(140, 100)])

    files = CodexSessionFiles(root)
    assert files.context_percent("missing") is None
    assert files.context_percent("zero-window") is None
    assert files.context_percent("boolean") is None
    assert files.context_percent("overflow") == 100


def rate_limited(primary, secondary=None, plan="team", timestamp="2026-09-22T14:31:09.229Z"):
    """A `token_count` record the way Codex writes it: the rate limits ride along with the tokens."""
    record = token_count(100, 1000)
    record["timestamp"] = timestamp
    record["payload"]["rate_limits"] = {"limit_id": "codex", "primary": primary, "secondary": secondary, "plan_type": plan}
    return record


def test_rate_limits_come_from_the_newest_record_of_the_newest_rollout(tmp_path):
    # Account-wide, so whichever session wrote last is the truth -- not the one Shellforge happens to
    # track. The record's own timestamp is the age of the number, not when we read it.
    root = tmp_path / "sessions"
    older = write_rollout(root, "older", [rate_limited({"used_percent": 10.0, "window_minutes": 10080, "resets_at": 1},
                                                       timestamp="2026-09-22T10:00:00.000Z")])
    newer = write_rollout(root, "newer", [
        rate_limited({"used_percent": 20.0, "window_minutes": 10080, "resets_at": 2}, timestamp="2026-09-22T12:00:00.000Z"),
        token_count(5, 1000),  # a later token_count without rate limits does not erase them
        rate_limited({"used_percent": 52.0, "window_minutes": 10080, "resets_at": 1790582049}, timestamp="2026-09-22T14:31:09.229Z"),
        "{unfinished",
    ])
    import os
    os.utime(older, ns=(1, 1))
    os.utime(newer, ns=(2, 2))

    limits, at = CodexSessionFiles(root).rate_limits()
    assert limits["primary"] == {"used_percent": 52.0, "window_minutes": 10080, "resets_at": 1790582049}
    assert limits["plan_type"] == "team"
    assert at == 1790087469  # 2026-09-22T14:31:09Z


def test_rate_limits_are_none_without_a_usable_record(tmp_path):
    root = tmp_path / "sessions"
    assert CodexSessionFiles(root).rate_limits() is None  # no sessions dir at all
    write_rollout(root, "tokens-only", [token_count(1, 10)])
    write_rollout(root, "not-a-dict", [{"type": "event_msg", "timestamp": "2026-09-22T14:31:09Z",
                                        "payload": {"type": "token_count", "rate_limits": ["nope"]}}])
    assert CodexSessionFiles(root).rate_limits() is None


def test_rate_limits_without_a_timestamp_still_count_and_age_as_unknown(tmp_path):
    root = tmp_path / "sessions"
    record = rate_limited({"used_percent": 3.0, "window_minutes": 300, "resets_at": None})
    del record["timestamp"]
    write_rollout(root, "t", [record])
    limits, at = CodexSessionFiles(root).rate_limits()
    assert limits["primary"]["used_percent"] == 3.0 and at is None


def test_rate_limits_are_not_reread_until_a_rollout_changes(tmp_path, monkeypatch):
    # The tick asks every two seconds; a rollout nobody has written to is not read again.
    root = tmp_path / "sessions"
    path = write_rollout(root, "t", [rate_limited({"used_percent": 52.0, "window_minutes": 10080, "resets_at": 1})])
    files = CodexSessionFiles(root)
    reads = []
    real = CodexSessionFiles._lines_reverse
    monkeypatch.setattr(CodexSessionFiles, "_lines_reverse", staticmethod(lambda p, *a, **k: reads.append(p) or real(p, *a, **k)))

    first = files.rate_limits()
    assert files.rate_limits() == first and reads == [path]

    import os
    with path.open("a") as stream:
        stream.write(json.dumps(rate_limited({"used_percent": 53.0, "window_minutes": 10080, "resets_at": 1})) + "\n")
    os.utime(path, ns=(path.stat().st_mtime_ns + 1, path.stat().st_mtime_ns + 1))
    limits, _ = files.rate_limits()
    assert limits["primary"]["used_percent"] == 53.0 and reads == [path], "the append is read forward, not the file again"


def test_rejects_non_finite_codex_context_numbers(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "inf-window", [token_count(42, float("inf"))])
    write_rollout(root, "nan-total", [token_count(float("nan"), 100)])
    files = CodexSessionFiles(root)
    assert files.context_percent("inf-window") is None
    assert files.context_percent("nan-total") is None


class Clock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now


def limits(percent):
    return rate_limited({"used_percent": percent, "window_minutes": 10080, "resets_at": 1})


def test_the_tree_is_relisted_at_most_every_list_interval(tmp_path):
    root, clock = tmp_path / "sessions", Clock()
    first = write_rollout(root, "first", [limits(10.0)])
    os.utime(first, ns=(1, 1))
    files = CodexSessionFiles(root, clock=clock)
    assert files.rate_limits()[0]["primary"]["used_percent"] == 10.0

    # A newer rollout in a recent day's directory -- a session started yesterday -- waits for the
    # next listing...
    recent = write_rollout(root, "recent", [limits(20.0)], day=(datetime.now() - timedelta(days=3)).strftime("%Y/%m/%d"))
    os.utime(recent, ns=(2, 2))
    assert files.rate_limits()[0]["primary"]["used_percent"] == 10.0
    clock.now += LIST_SECONDS
    assert files.rate_limits()[0]["primary"]["used_percent"] == 20.0

    # ...while one written under today's date, where a new Codex session writes, is seen at once.
    today = write_rollout(root, "today", [limits(30.0)], day=datetime.now().strftime("%Y/%m/%d"))
    os.utime(today, ns=(3, 3))
    assert files.rate_limits()[0]["primary"]["used_percent"] == 30.0


def test_context_is_not_reparsed_until_its_rollout_changes(tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    path = write_rollout(root, "t", [token_count(10, 100)])
    files = CodexSessionFiles(root)
    reads = []
    real = CodexSessionFiles._lines_reverse
    monkeypatch.setattr(CodexSessionFiles, "_lines_reverse", staticmethod(lambda p, *a, **k: reads.append(p) or real(p, *a, **k)))

    assert files.context_percent("t") == 10
    assert files.context_percent("t") == 10 and reads == [path]
    with path.open("a") as stream:
        stream.write(json.dumps(token_count(20, 100)) + "\n")
    assert files.context_percent("t") == 20 and reads == [path], "the append is read forward, not the file again"


def test_a_thread_without_a_rollout_is_not_searched_for_across_the_tree_every_tick(tmp_path):
    root, clock = tmp_path / "sessions", Clock()
    files = CodexSessionFiles(root, clock=clock)
    write_rollout(root, "other", [token_count(1, 100)])
    assert files.context_percent("late") is None

    write_rollout(root, "late", [token_count(40, 100)], day="2001/01/01")
    assert files.context_percent("late") is None
    clock.now += LIST_SECONDS
    assert files.context_percent("late") == 40

    # A brand-new thread's rollout appears under today's date and is found without waiting.
    assert files.context_percent("new") is None
    write_rollout(root, "new", [token_count(7, 100)], day=datetime.now().strftime("%Y/%m/%d"))
    assert files.context_percent("new") == 7


def test_a_rollout_is_scanned_for_token_counts_without_parsing_every_line(tmp_path, monkeypatch):
    """Most of a rollout is messages and tool output, and one with no `token_count` at all is read
    in full on every poll while Codex writes to it: its lines are looked for as bytes, and only a
    candidate is parsed."""
    from shellforged import codex_sessions

    root = tmp_path / "sessions"
    chatter = {"type": "response_item", "payload": {"type": "message", "content": "hello"}}
    write_rollout(root, "thread-1", [token_count(42, 100), *[chatter] * 50])
    parsed = []

    def counting_loads(line, *args, **kwargs):
        parsed.append(line)
        return json.loads(line, *args, **kwargs)

    # The module's own name for json, not the json module every other caller shares.
    monkeypatch.setattr(codex_sessions, "json", SimpleNamespace(loads=counting_loads))

    assert CodexSessionFiles(root).context_percent("thread-1") == 42
    assert len(parsed) == 1


def test_a_line_that_mentions_token_count_without_being_one_is_still_skipped(tmp_path):
    root = tmp_path / "sessions"
    quoting = {"type": "response_item", "payload": {"type": "message", "content": 'grep "token_count" rollout.jsonl'}}
    write_rollout(root, "thread-1", [token_count(42, 100), quoting])

    assert CodexSessionFiles(root).context_percent("thread-1") == 42


@pytest.mark.parametrize("block_size", [1, 2, 3, 7, 16, 64, 4096])
def test_matching_lines_are_found_whichever_block_they_straddle(tmp_path, block_size):
    lines = [b"plain one", b'{"a": "token_count", "n": 1}', b"", b"x" * 40, b'"token_count"', b"tail", b'{"token_count": 2}']
    for ending in (b"\n", b""):
        path = tmp_path / f"rollout-{block_size}-{len(ending)}.jsonl"
        path.write_bytes(b"\n".join(lines) + ending)

        found = list(CodexSessionFiles._lines_reverse(path, b'"token_count"', block_size))

        assert found == [lines[6], lines[4], lines[1]]


@pytest.mark.parametrize("block_size", [1, 5, 16, 64])
def test_a_record_spanning_several_blocks_is_read_whole(tmp_path, block_size):
    # A long tool output between two token counts, many blocks long, and one that starts the file.
    long_record = b'{"type": "response_item", "output": "' + b"y" * 1000 + b'"}'
    long_count = b'{"token_count": "' + b"z" * 300 + b'"}'
    lines = [long_count, b'{"token_count": 1}', long_record, b'{"token_count": 2}', long_record]
    for ending in (b"\n", b""):
        path = tmp_path / f"rollout-long-{block_size}-{len(ending)}.jsonl"
        path.write_bytes(b"\n".join(lines) + ending)

        assert list(CodexSessionFiles._lines_reverse(path, b'"token_count"', block_size)) == [lines[3], lines[1], lines[0]]
        assert list(CodexSessionFiles._lines_reverse(path, b"", block_size)) == list(reversed(lines))


def test_a_threads_tally_is_its_newest_total(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "t1", [meta("t1"), totals(100, 60, 5), totals(3_283_279, 3_093_248, 18_391)])
    assert CodexSessionFiles(root).tally("t1") == TokenTally(3_283_279, 3_093_248, 18_391)


def test_review_spawned_and_nested_children_are_added_and_strangers_are_not(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "t1", [meta("t1"), totals(1_000, 900, 10)])
    write_rollout(root, "review", [meta("review", session_id="t1", parent="t1"), totals(800, 700, 20)])
    write_rollout(root, "spawn", [meta("spawn", session_id="t1", spawned_by="t1"), totals(400, 300, 30)])
    write_rollout(root, "grandchild", [meta("grandchild", parent="spawn"), totals(40, 0, 4)])
    write_rollout(root, "stranger", [meta("stranger"), totals(9_999, 0, 999)])
    assert CodexSessionFiles(root).tally("t1") == TokenTally(2_240, 1_900, 64)


def test_a_child_written_on_a_later_day_is_found(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "t1", [meta("t1"), totals(10, 0, 1)], day="2026/09/22")
    write_rollout(root, "late", [meta("late", parent="t1"), totals(5, 0, 1)], day="2026/09/23")
    assert CodexSessionFiles(root).tally("t1") == TokenTally(15, 0, 2)


def test_a_rollout_without_totals_adds_nothing(tmp_path):
    root = tmp_path / "sessions"
    write_rollout(root, "t1", [meta("t1")])
    assert CodexSessionFiles(root).tally("t1") is None
    write_rollout(root, "child", [meta("child", parent="t1"), totals(5, 1, 1)])
    assert CodexSessionFiles(root).tally("t1") == TokenTally(5, 1, 1)


def test_totals_are_not_reread_until_a_rollout_changes(tmp_path, monkeypatch):
    root, reads = tmp_path / "sessions", []
    write_rollout(root, "t1", [meta("t1"), totals(10, 0, 1)])
    files = CodexSessionFiles(root)
    original = files._read_fresh
    monkeypatch.setattr(files, "_read_fresh", lambda *a: (reads.append(a[0]), original(*a))[1])
    files.tally("t1")
    files.tally("t1")
    assert len(reads) == 1


def grow(path, *records):
    with path.open("a") as stream:
        stream.write("".join((json.dumps(r) if isinstance(r, dict) else r) + "\n" for r in records))


def count_reads(monkeypatch):
    """Every byte the module reads from a rollout, by path."""
    from pathlib import Path
    read: dict = {}
    real_open = Path.open

    class Counting:
        def __init__(self, stream, path):
            self._stream, self._path = stream, path

        def read(self, *a):
            data = self._stream.read(*a)
            read[self._path] = read.get(self._path, 0) + len(data)
            return data

        def __getattr__(self, name):
            return getattr(self._stream, name)

        def __enter__(self):
            return self

        def __exit__(self, *a):
            return self._stream.__exit__(*a)

    def counting_open(self, mode="r", *a, **k):
        stream = real_open(self, mode, *a, **k)
        return Counting(stream, self) if "b" in mode and self.suffix == ".jsonl" else stream

    monkeypatch.setattr(Path, "open", counting_open)
    return read


def test_a_rollout_without_rate_limits_is_read_whole_once_then_only_its_new_end(tmp_path, monkeypatch):
    """Codex signed in with an API key writes no rate limits: the rollout was read to its start on
    every tick it grew. It is read whole once; from then on only what was appended."""
    root = tmp_path / "sessions"
    chatter = {"type": "response_item", "payload": {"type": "message", "content": "x" * 2000}}
    path = write_rollout(root, "t", [token_count(10, 100), *[chatter] * 200])
    size = path.stat().st_size
    files = CodexSessionFiles(root)
    read = count_reads(monkeypatch)
    assert files.rate_limits() is None
    assert read[path] >= size
    read.clear()
    grow(path, chatter, token_count(20, 100))
    assert files.rate_limits() is None
    assert read[path] < size // 10, "only the appended lines are read"
    grow(path, limits(41.0))
    assert files.rate_limits()[0]["primary"]["used_percent"] == 41.0


def test_one_read_of_a_rollout_serves_its_limits_context_and_total(tmp_path, monkeypatch):
    root = tmp_path / "sessions"
    record = limits(12.0)
    record["payload"]["info"]["total_token_usage"] = {"input_tokens": 30, "cached_input_tokens": 0, "output_tokens": 3}
    write_rollout(root, "t", [meta("t"), record])
    files = CodexSessionFiles(root)
    reads = []
    real = CodexSessionFiles._lines_reverse
    monkeypatch.setattr(CodexSessionFiles, "_lines_reverse", staticmethod(lambda p, *a, **k: reads.append(p) or real(p, *a, **k)))
    assert files.rate_limits()[0]["primary"]["used_percent"] == 12.0
    assert files.context_percent("t") == 10
    assert files.tally("t") == TokenTally(30, 0, 3)
    assert len(reads) == 1


def test_a_line_still_being_written_is_read_once_it_is_whole(tmp_path):
    root = tmp_path / "sessions"
    path = write_rollout(root, "t", [token_count(10, 100)])
    files = CodexSessionFiles(root)
    assert files.context_percent("t") == 10
    line = json.dumps(token_count(30, 100))
    with path.open("a") as stream:
        stream.write(line[:15])
    assert files.context_percent("t") == 10
    with path.open("a") as stream:
        stream.write(line[15:] + "\n")
    assert files.context_percent("t") == 30


def test_a_rollout_replaced_or_cut_short_is_read_again_from_its_end(tmp_path):
    root = tmp_path / "sessions"
    path = write_rollout(root, "t", [token_count(10, 100), token_count(20, 100)])
    files = CodexSessionFiles(root)
    assert files.context_percent("t") == 20
    path.write_text(json.dumps(token_count(5, 100)) + "\n")  # shorter than the cursor
    assert files.context_percent("t") == 5
    replacement = path.with_name("replacement.tmp")
    replacement.write_text(json.dumps(token_count(7, 100)) + "\n" + json.dumps(token_count(8, 100)) + "\n" * 5)
    os.replace(replacement, path)  # another file in its place, longer than the cursor
    assert files.context_percent("t") == 8


def test_a_threads_day_directories_are_listed_again_only_when_one_changes(tmp_path, monkeypatch):
    import pathlib
    root = tmp_path / "sessions"
    write_rollout(root, "t1", [meta("t1"), totals(10, 0, 1)])
    files = CodexSessionFiles(root)
    assert files.tally("t1") == TokenTally(10, 0, 1)
    globs = []
    real_glob = pathlib.Path.glob
    monkeypatch.setattr(pathlib.Path, "glob", lambda self, *a, **k: globs.append(self) or real_glob(self, *a, **k))
    assert files.tally("t1") == TokenTally(10, 0, 1)
    assert globs == [], "nothing changed in any day directory"
    child = write_rollout(root, "c1", [meta("c1", parent="t1"), totals(5, 0, 1)])
    os.utime(child.parent, ns=(child.parent.stat().st_mtime_ns + 1,) * 2)
    assert files.tally("t1") == TokenTally(15, 0, 2)
    assert globs == [child.parent]


def test_after_the_first_listing_only_recent_days_are_listed(tmp_path, monkeypatch):
    """The sessions tree holds every rollout Codex ever wrote: listed whole every LIST_SECONDS, with no
    Codex tab open, it cost a walk of years of directories. Only the first listing walks it -- what
    was written last before the daemon started may be anywhere -- and the rest list the days since
    RECENT_DAYS ago, where any rollout written lately is unless a tracked thread's own."""
    import pathlib

    from shellforged.codex_sessions import RECENT_DAYS
    root, clock = tmp_path / "sessions", Clock()
    first = write_rollout(root, "first", [limits(10.0)], day="2001/01/01")
    os.utime(first, ns=(1, 1))
    files = CodexSessionFiles(root, clock=clock)
    assert files.rate_limits()[0]["primary"]["used_percent"] == 10.0, "the first listing walks the tree"

    monkeypatch.setattr(pathlib.Path, "rglob", lambda self, *a, **k: pytest.fail("the whole tree was listed again"))
    older = write_rollout(root, "older", [limits(20.0)], day="2002/01/01")
    os.utime(older, ns=(2, 2))
    edge = write_rollout(root, "edge", [limits(30.0)],
                         day=(datetime.now() - timedelta(days=RECENT_DAYS)).strftime("%Y/%m/%d"))
    os.utime(edge, ns=(3, 3))
    clock.now += LIST_SECONDS
    assert files.rate_limits()[0]["primary"]["used_percent"] == 30.0

    # A rollout already seen stays among the candidates however old its day: Codex appends to it.
    os.utime(first, ns=(4, 4))
    clock.now += LIST_SECONDS
    assert files.rate_limits()[0]["primary"]["used_percent"] == 10.0
