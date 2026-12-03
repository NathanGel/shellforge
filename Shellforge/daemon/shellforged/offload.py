"""Blocking work for a worker thread that cannot hold the daemon open."""
from __future__ import annotations
import asyncio
import queue
import threading
from collections.abc import Callable
from typing import Any, TypeVar

T = TypeVar("T")

#: How long a `DetachedWorker`'s thread waits for its next piece of work before it ends. Longer than
#: the idle poll, so a check every tick keeps one thread; a worker not asked for a while holds none.
WORKER_KEEP_SECONDS = 30.0


def run_detached(work: Callable[[], T]) -> asyncio.Future[T]:
    """`work`, run on a daemon thread, resolving the returned future on the running loop.

    `asyncio.to_thread` runs on the loop's default executor, which `asyncio.run` joins on exit
    (forever on Python 3.11, 300 s from 3.12). A `stat` stuck on a dead mount, or an osascript
    waiting on a permission dialog, would hold an otherwise finished daemon open after it had
    unlinked its socket. A daemon thread dies with the process instead. Cancelling the future
    abandons the thread's result; it cannot stop the thread."""
    loop = asyncio.get_running_loop()
    future: asyncio.Future[T] = loop.create_future()
    threading.Thread(target=_run, args=(loop, future, work), name="shellforged-offload", daemon=True).start()
    return future


class DetachedWorker:
    """`run_detached` for work that comes back every tick: one daemon thread, kept while work keeps
    coming, rather than a new one per run. It runs one piece at a time, in the order given, so a
    piece stuck on a hung mount holds back the ones after it: give each kind of work its own worker,
    and none a second piece while the first still runs. Its thread ends WORKER_KEEP_SECONDS after
    its last piece; the next one starts another."""

    def __init__(self, name: str = "shellforged-offload", keep_seconds: float = WORKER_KEEP_SECONDS):
        self._name, self._keep_seconds = name, keep_seconds
        self._queue: queue.SimpleQueue[tuple[asyncio.AbstractEventLoop, asyncio.Future[Any], Callable[[], Any]]] = queue.SimpleQueue()
        self._lock = threading.Lock()
        self._thread: threading.Thread | None = None

    def submit(self, work: Callable[[], T]) -> asyncio.Future[T]:
        loop = asyncio.get_running_loop()
        future: asyncio.Future[T] = loop.create_future()
        self._queue.put((loop, future, work))
        with self._lock:
            if self._thread is None:
                self._thread = threading.Thread(target=self._serve, name=self._name, daemon=True)
                self._thread.start()
        return future

    def _serve(self) -> None:
        while True:
            try:
                loop, future, work = self._queue.get(timeout=self._keep_seconds)
            except queue.Empty:
                with self._lock:
                    # A piece put while the wait timed out is served here, not left for a thread
                    # `submit` would no longer start.
                    if self._queue.empty():
                        self._thread = None
                        return
                continue
            _run(loop, future, work)


def _run(loop: asyncio.AbstractEventLoop, future: asyncio.Future[T], work: Callable[[], T]) -> None:
    """`work`'s result or error, handed to `future` on `loop`."""
    result: T | None = None
    error: BaseException | None = None
    try:
        result = work()
    except BaseException as exc:  # noqa: BLE001 - handed to whoever awaits the future
        error = exc

    def settle() -> None:
        if future.done():  # cancelled while the thread ran
            return
        if error is not None:
            future.set_exception(error)
        else:
            future.set_result(result)  # type: ignore[arg-type]

    try:
        loop.call_soon_threadsafe(settle)
    except RuntimeError:  # the loop closed first: nobody is waiting
        pass
