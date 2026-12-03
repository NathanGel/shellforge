from __future__ import annotations
import json
import math
import os
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from datetime import UTC, date, datetime, timedelta
from pathlib import Path
from typing import Any

from .models import TokenTally
from .usage import finite_number, whole_count

# How often the recent days' directories are listed again. In between, only the rollouts last seen
# to be the newest, the tracked threads' own and today's directory are looked at: a new session writes
# under today's date, and a resumed one appends to a rollout already known.
LIST_SECONDS = 30.0
# How many days before today a listing for the account's rate limits looks in. The tree holds every
# rollout Codex ever wrote, and it was walked whole every LIST_SECONDS even with no Codex tab open;
# only the first listing still walks it. A week is the longest rate-limit window: a record older
# than that says nothing still true.
RECENT_DAYS = 7
RECENT_KEPT = 8
# How many day directories after a thread's own are searched for its children: one long-running
# thread may outlive a few midnights, and a listing that grew without bound would cost every tick.
CHILD_DAYS = 31

# What every `token_count` record contains, so a line without it can be skipped unparsed.
_TOKEN_COUNT = b'"token_count"'

# How much of a rollout's new end is read at once.
FORWARD_BLOCK = 1 << 20


@dataclass(slots=True)
class _Scan:
    """What a rollout has said so far -- its newest rate limits, context fill and total -- and how far
    it has been read: a rollout only grows, so the next read starts at `cursor`, never at its end
    again. `cursor` is the end of its last whole line; `inode` tells a file put in its place."""
    inode: int
    cursor: int
    limits: tuple[dict[str, Any], int | None] | None = None
    context: int | None = None
    total: TokenTally | None = None


class CodexSessionFiles:
    def __init__(self, root: Path | None = None, clock: Callable[[], float] = time.monotonic):
        self.root = root or Path.home() / ".codex" / "sessions"
        self._clock = clock
        self._paths: dict[str, Path] = {}
        # Thread id -> when a full listing last failed to find its rollout.
        self._missed: dict[str, float] = {}
        self._listed_at: float | None = None
        self._recent: list[Path] = []
        # Each rollout read so far: what it said and how far it was read (`_scan`).
        self._scans: dict[Path, _Scan] = {}
        # Each day directory as last listed, by its mtime: a rollout made in it changes that.
        self._listings: dict[Path, tuple[int, list[Path]]] = {}
        # Thread id -> the day directories' mtimes its descendants were last found under, and them.
        self._families: dict[str, tuple[tuple[Path, tuple[int | None, ...]], list[Path]]] = {}
        # Each rollout's (thread id, session id, parent thread id), from its first record, which
        # never changes. Kept from the earliest day a running thread is on (`retain`).
        self._lineage: dict[Path, tuple[str | None, str | None, str | None]] = {}
        # Thread id -> the rollouts of its subagents as last found, for `retain`.
        self._children: dict[str, list[Path]] = {}
        # The rollouts `rate_limits()` last consulted, by (path, mtime), and what they said: the
        # tick asks every two seconds, and a file nobody has written to has nothing new to say.
        self._limits_seen: tuple[tuple[Path, int], ...] | None = None
        self._limits_answer: tuple[dict[str, Any], int | None] | None = None

    def retain(self, session_ids: set[str]) -> None:
        """Drops what is cached for threads no tab is running any more."""
        for cache in (self._paths, self._missed, self._children, self._families):
            for session_id in cache.keys() - session_ids:
                del cache[session_id]
        self._prune_scans()
        # A running thread's children are looked for from its day to CHILD_DAYS after it: lineage
        # outside every such window is never asked again; with no thread running, none is.
        starts = {day for path in self._paths.values() if path is not None and (day := self._day(path)) is not None}

        def needed(day: date | None) -> bool:
            return day is not None and any(start <= day <= start + timedelta(days=CHILD_DAYS) for start in starts)

        for path in list(self._lineage):
            if not needed(self._day(path)):
                del self._lineage[path]
        # A day directory's listing is kept while a thread's children or the rate limits may be looked for in it.
        recent = min(date.today(), datetime.now(UTC).date()) - timedelta(days=RECENT_DAYS)
        for folder in list(self._listings):
            day = self._day(folder / "rollout")
            if not needed(day) and (day is None or day < recent):
                del self._listings[folder]

    def _prune_scans(self) -> None:
        """Drops what was read of rollouts that are no running thread's, no child's and no rate-limit candidate's."""
        kept = {*self._paths.values(), *(p for paths in self._children.values() for p in paths), *self._recent}
        for path in self._scans.keys() - kept:
            del self._scans[path]

    def _day(self, path: Path) -> date | None:
        """The day directory a rollout is in."""
        try:
            return date(*map(int, path.relative_to(self.root).parts[:3]))
        except (ValueError, TypeError):
            return None

    def context_percent(self, session_id: str) -> int | None:
        path = self._path_for(session_id)
        if path is None:
            return None
        scan = self._scan(path)
        return scan.context if scan is not None else None

    def _scan(self, path: Path) -> _Scan | None:
        """What `path` has said so far, reading only what was added since it was last read. The first
        read goes back from its end and stops once it has all three readings; later ones go forward
        from the cursor over the lines appended since. None when it cannot be read."""
        try:
            st = path.stat()
        except OSError:
            return None
        scan = self._scans.get(path)
        if scan is not None and scan.inode == st.st_ino and st.st_size >= scan.cursor:
            if st.st_size > scan.cursor:
                self._read_forward(path, scan, st.st_size)
            return scan
        scan = self._scans[path] = self._read_fresh(path, st.st_ino, st.st_size)
        return scan

    def _read_fresh(self, path: Path, inode: int, size: int) -> _Scan:
        end = _whole_lines_end(path, size)
        scan = _Scan(inode, end)
        found_limits = found_context = found_total = False
        for record, payload in self._token_counts(path, end):
            if not found_limits and (limits := _limits_of(record, payload)) is not None:
                scan.limits, found_limits = limits, True
            if not found_context and (context := _context_of(payload)) is not None:
                scan.context, found_context = context, True
            if not found_total and (total := _total_of(payload)) is not None:
                scan.total, found_total = total, True
            if found_limits and found_context and found_total:
                break
        return scan

    @staticmethod
    def _read_forward(path: Path, scan: _Scan, size: int) -> None:
        """The whole lines appended to `path` since `scan.cursor`, oldest first: each newer reading
        replaces the one held. A line still being written waits for the next read."""
        try:
            with path.open("rb") as stream:
                stream.seek(scan.cursor)
                pending = b""
                position = scan.cursor
                while position < size:
                    block = stream.read(min(FORWARD_BLOCK, size - position))
                    if not block:
                        break
                    position += len(block)
                    pending += block
                    last = pending.rfind(b"\n")
                    if last < 0:
                        continue
                    whole, pending = pending[:last], pending[last + 1:]
                    scan.cursor += last + 1
                    if _TOKEN_COUNT not in whole:
                        continue
                    for line in whole.split(b"\n"):
                        if _TOKEN_COUNT in line and (parsed := _token_count(line)) is not None:
                            record, payload = parsed
                            if (limits := _limits_of(record, payload)) is not None:
                                scan.limits = limits
                            if (context := _context_of(payload)) is not None:
                                scan.context = context
                            if (total := _total_of(payload)) is not None:
                                scan.total = total
        except OSError:
            return

    def tally(self, thread_id: str) -> TokenTally | None:
        """What the thread has spent with its subagents'. Codex keeps each child's tokens in the
        child's own rollout and none in the parent's (a review child's 798,760 against its parent's
        whole 24,212), so the parent's total alone would leave them out."""
        path = self._path_for(thread_id)
        if path is None:
            return None
        children = self._children[thread_id] = self._descendants(thread_id, path)
        return TokenTally.combined(total for p in (path, *children) if (total := self._total(p)) is not None)

    def _descendants(self, thread_id: str, path: Path) -> list[Path]:
        """The rollouts started under `thread_id` at any depth: a child names its parent thread
        (`parent_thread_id`, or its spawn's) and its conversation's root (`session_id`). A child starts
        after its parent, so only the parent's day directory and the ones since are looked in. Found
        again only once one of those directories has had a rollout added, or one's lineage was unknown."""
        folders = self._day_folders_since(path)
        key = (path, tuple(_mtime(folder) for folder in folders))
        if (known := self._families.get(thread_id)) is not None and known[0] == key:
            return known[1]
        listed = [p for folder in folders for p in self._list_dir(folder)]
        lineages = {p: self._lineage_of(p) for p in listed if p != path}
        family, found = {thread_id}, set()
        grew = True
        while grew:
            grew = False
            for p, (own, root, parent) in lineages.items():
                if p not in found and own != thread_id and (root in family or parent in family):
                    found.add(p)
                    grew = True
                    if own:
                        family.add(own)
        children = sorted(found)
        # A rollout whose first line was not written yet may turn out a child: asked again next time.
        if all(p in self._lineage for p in lineages):
            self._families[thread_id] = (key, children)
        else:
            self._families.pop(thread_id, None)
        return children

    def _day_folders_since(self, path: Path) -> list[Path]:
        """`path`'s day directory and each one after it, up to today (local or UTC)."""
        if (first := self._day(path)) is None:
            return []
        last = min(max(date.today(), datetime.now(UTC).date()), first + timedelta(days=CHILD_DAYS))
        return [self.root / f"{first + timedelta(days=offset):%Y/%m/%d}" for offset in range((last - first).days + 1)]

    def _list_recent_days(self) -> list[Path]:
        """The rollouts in the directories of the last RECENT_DAYS days and today, local or UTC."""
        first = min(date.today(), datetime.now(UTC).date()) - timedelta(days=RECENT_DAYS)
        return self._list_days(first, max(date.today(), datetime.now(UTC).date()))

    def _list_days(self, first: date, last: date) -> list[Path]:
        """The rollouts in the day directories from `first` to `last`, both included."""
        found: list[Path] = []
        for offset in range((last - first).days + 1):
            found += self._list_dir(self.root / f"{first + timedelta(days=offset):%Y/%m/%d}")
        return found

    def _list_dir(self, folder: Path) -> list[Path]:
        """The rollouts in one day directory, listed again only once its mtime changes: a rollout
        added to it, or one removed."""
        if (mtime := _mtime(folder)) is None:
            self._listings.pop(folder, None)
            return []
        if (listing := self._listings.get(folder)) is not None and listing[0] == mtime:
            return listing[1]
        try:
            found = list(folder.glob("rollout-*.jsonl"))
        except OSError:
            return []
        self._listings[folder] = (mtime, found)
        return found

    def _lineage_of(self, path: Path) -> tuple[str | None, str | None, str | None]:
        if (known := self._lineage.get(path)) is not None:
            return known
        lineage = _read_lineage(path)
        if lineage is not None:  # a file without its first line yet is asked again next time
            self._lineage[path] = lineage
        return lineage or (None, None, None)

    def _total(self, path: Path) -> TokenTally | None:
        """The rollout's own spend, as far as it has been read."""
        scan = self._scan(path)
        return scan.total if scan is not None else None

    def rate_limits(self) -> tuple[dict[str, Any], int | None] | None:
        """The newest `rate_limits` block any Codex session has written, with the record's own
        timestamp (epoch seconds, None if unreadable) as the number's age. Rate limits are
        account-wide, so the most recently written rollout is the truth whichever session Shellforge
        happens to track -- and a Codex run outside Shellforge counts just the same. Only the few
        newest rollouts are consulted: a file without a single such record is read in full, and
        a hundred of them on every tick would not be."""
        newest = self._newest_rollouts(3)
        if newest == self._limits_seen:
            return self._limits_answer
        self._limits_seen, self._limits_answer = newest, self._read_rate_limits([path for path, _ in newest])
        self._prune_scans()
        return self._limits_answer

    def _read_rate_limits(self, paths: list[Path]) -> tuple[dict[str, Any], int | None] | None:
        """The newest rate limits of the first of `paths` that has any. A rollout without one is read
        to its start once, and from then on only as far as it has grown."""
        for path in paths:
            if (scan := self._scan(path)) is not None and scan.limits is not None:
                return scan.limits
        return None

    def _newest_rollouts(self, count: int) -> tuple[tuple[Path, int], ...]:
        """The `count` most recently written rollouts with their mtimes, newest first."""
        # The first listing walks the whole tree: the rollout written last before the daemon started
        # may be a long-running session's, under the day it began. Later ones keep it among the
        # candidates and list only the recent days, where any other rollout written since must be.
        if self._listed_at is None or self._clock() - self._listed_at >= LIST_SECONDS:
            listed = self._list_all() if self._listed_at is None else self._list_recent_days()
            self._listed_at = self._clock()
        else:
            listed = self._list_today()
        candidates = {*self._recent, *self._paths.values(), *listed}
        stamped = [(path, mtime) for path in candidates if (mtime := _mtime(path)) is not None]
        stamped.sort(key=lambda item: item[1], reverse=True)
        self._recent = [path for path, _ in stamped[:RECENT_KEPT]]
        return tuple(stamped[:count])

    def _path_for(self, session_id: str) -> Path | None:
        cached = self._paths.get(session_id)
        if cached is not None and cached.is_file():
            return cached
        # A thread whose rollout is nowhere is looked for across the whole tree once per
        # LIST_SECONDS; in between only under today's date, where a new thread's rollout appears.
        missed = self._missed.get(session_id)
        full = missed is None or self._clock() - missed >= LIST_SECONDS
        suffix = f"-{session_id}.jsonl"
        matches = [path for path in (self._list_all() if full else self._list_today()) if path.name.endswith(suffix)]
        path = max(matches, key=lambda item: _mtime(item) or -1, default=None)
        if path is None:
            if full:
                self._missed[session_id] = self._clock()
            return None
        self._missed.pop(session_id, None)
        self._paths[session_id] = path
        return path

    def _list_all(self) -> list[Path]:
        if not self.root.is_dir():
            return []
        try:
            return list(self.root.rglob("rollout-*.jsonl"))
        except OSError:
            return []

    def _list_today(self) -> list[Path]:
        days = {datetime.now().strftime("%Y/%m/%d"), datetime.now(UTC).strftime("%Y/%m/%d")}
        found: list[Path] = []
        for day in days:
            found += self._list_dir(self.root / day)
        return found

    @classmethod
    def _token_counts(cls, path: Path, end: int | None = None) -> Iterator[tuple[dict[str, Any], dict[str, Any]]]:
        """Every `token_count` event of a rollout, newest first, with the record that carries it; only
        those before byte `end`, when given."""
        # Most of a rollout is messages and tool output: parsing them to find that they are not
        # token counts made a rollout with none cost tens of milliseconds a megabyte.
        for line in cls._lines_reverse(path, _TOKEN_COUNT, end=end):
            if (parsed := _token_count(line)) is not None:
                yield parsed

    @staticmethod
    def _lines_reverse(path: Path, containing: bytes = b"", block_size: int = 64 * 1024,
                       end: int | None = None) -> Iterator[bytes]:
        """The lines of `path` that contain `containing`, last first. A block holding none is not
        even split into lines. A line longer than a block is kept as its blocks, newest read first,
        and joined once its start is found: only each new block is searched for a newline, so one
        long record costs its length, not its length squared. With `end`, only the bytes before it."""
        try:
            with path.open("rb") as stream:
                position = stream.seek(0, os.SEEK_END) if end is None else end
                # The line being read, which began in a block not read yet: its pieces, last first.
                pending: list[bytes] = []
                while position > 0:
                    size = min(block_size, position)
                    position -= size
                    stream.seek(position)
                    block = stream.read(size)
                    last = block.rfind(b"\n")
                    if last < 0:
                        pending.append(block)
                        continue
                    pending.append(block[last + 1:])
                    line = b"".join(reversed(pending))
                    if line and containing in line:
                        yield line
                    first = block.find(b"\n")  # the first line may continue into the block before
                    pending = [block[:first]]
                    middle = block[first + 1:last]
                    if first == last or containing not in middle:
                        continue
                    for line in reversed(middle.split(b"\n")):
                        if line and containing in line:
                            yield line
                if (line := b"".join(reversed(pending))) and containing in line:
                    yield line
        except OSError:
            return


def _whole_lines_end(path: Path, size: int, block_size: int = 64 * 1024) -> int:
    """Where the last whole line of `path`'s first `size` bytes ends: just after its last newline, 0 for none."""
    try:
        with path.open("rb") as stream:
            position = size
            while position > 0:
                step = min(block_size, position)
                position -= step
                stream.seek(position)
                if (last := stream.read(step).rfind(b"\n")) >= 0:
                    return position + last + 1
    except OSError:
        pass
    return 0


def _token_count(line: bytes) -> tuple[dict[str, Any], dict[str, Any]] | None:
    """The record and payload of a `token_count` event line, None for any other line."""
    try:
        record = json.loads(line)
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(record, dict) or record.get("type") != "event_msg":
        return None
    payload = record.get("payload")
    if isinstance(payload, dict) and payload.get("type") == "token_count":
        return record, payload
    return None


def _limits_of(record: dict[str, Any], payload: dict[str, Any]) -> tuple[dict[str, Any], int | None] | None:
    """A token count's account rate limits, with the record's own timestamp as their age."""
    limits = payload.get("rate_limits")
    return (limits, _epoch(record.get("timestamp"))) if isinstance(limits, dict) else None


def _context_of(payload: dict[str, Any]) -> int | None:
    """How full the context window was at a token count, in whole percent."""
    info = payload.get("info")
    last = info.get("last_token_usage") if isinstance(info, dict) else None
    total = finite_number(last.get("total_tokens")) if isinstance(last, dict) else None
    window = finite_number(info.get("model_context_window")) if isinstance(info, dict) else None
    if total is None or window is None or window <= 0:
        return None
    percent = total / window * 100
    if not math.isfinite(percent):
        return None
    return max(0, min(100, round(percent)))


def _total_of(payload: dict[str, Any]) -> TokenTally | None:
    """A token count's `total_token_usage`. Its `input_tokens` already counts the cache
    (`total_tokens` = input + output in every rollout measured)."""
    info = payload.get("info")
    usage = info.get("total_token_usage") if isinstance(info, dict) else None
    if not isinstance(usage, dict):
        return None
    spent_in, spent_out = whole_count(usage.get("input_tokens")), whole_count(usage.get("output_tokens"))
    if spent_in is None or spent_out is None:
        return None
    read, written = whole_count(usage.get("cached_input_tokens")), whole_count(usage.get("cache_write_input_tokens")) or 0
    return TokenTally(spent_in, None if read is None else read + written, spent_out)


def _mtime(path: Path) -> int | None:
    try:
        return path.stat().st_mtime_ns
    except OSError:
        return None


def _epoch(timestamp: Any) -> int | None:
    """Codex stamps records in RFC 3339 UTC (`2026-09-22T14:31:09.229Z`)."""
    if not isinstance(timestamp, str):
        return None
    try:
        parsed = datetime.fromisoformat(timestamp)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=UTC)
    return int(parsed.timestamp())


def _read_lineage(path: Path) -> tuple[str | None, str | None, str | None] | None:
    """A rollout's (thread id, session id, parent thread id) from its first record, the session's
    meta; three Nones for a file that starts with anything else, and None while its first line is
    still being written."""
    try:
        with path.open("rb") as stream:
            line = stream.readline()
    except OSError:
        return None
    if not line.endswith(b"\n"):
        return None
    try:
        record = json.loads(line)
    except (UnicodeDecodeError, ValueError):
        return (None, None, None)
    payload = record.get("payload") if isinstance(record, dict) and record.get("type") == "session_meta" else None
    if not isinstance(payload, dict):
        return (None, None, None)
    return (_string(payload.get("id")), _string(payload.get("session_id")),
            _string(payload.get("parent_thread_id")) or _spawned_by(payload.get("source")))


def _spawned_by(source: Any) -> str | None:
    """The parent a spawned subagent names in `source.subagent.thread_spawn`."""
    for key in ("subagent", "thread_spawn"):
        source = source.get(key) if isinstance(source, dict) else None
    return _string(source.get("parent_thread_id")) if isinstance(source, dict) else None


def _string(value: Any) -> str | None:
    return value if isinstance(value, str) and value else None
