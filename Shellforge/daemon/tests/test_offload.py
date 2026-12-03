import asyncio
import threading

import pytest

from shellforged.offload import run_detached


async def test_it_answers_what_the_work_returns():
    assert await run_detached(lambda: 7) == 7


async def test_it_raises_what_the_work_raises():
    def broken():
        raise ValueError("boom")

    with pytest.raises(ValueError, match="boom"):
        await run_detached(broken)


async def test_work_that_finishes_after_its_future_was_cancelled_disturbs_nothing():
    release, handled = threading.Event(), []
    asyncio.get_running_loop().set_exception_handler(lambda loop, context: handled.append(context))
    future = run_detached(lambda: release.wait(5))
    future.cancel()
    release.set()
    await asyncio.sleep(0.05)
    assert future.cancelled() and handled == []


async def test_a_worker_runs_each_piece_on_the_thread_it_kept():
    """A check every tick reuses one thread rather than starting one per run."""
    from shellforged.offload import DetachedWorker
    worker = DetachedWorker()
    first = await worker.submit(threading.get_ident)
    second = await worker.submit(threading.get_ident)
    assert first == second != threading.get_ident()


async def test_a_worker_answers_and_raises_as_run_detached_does():
    from shellforged.offload import DetachedWorker
    worker = DetachedWorker()

    def broken():
        raise ValueError("boom")

    assert await worker.submit(lambda: 7) == 7
    with pytest.raises(ValueError, match="boom"):
        await worker.submit(broken)
    assert await worker.submit(lambda: 8) == 8, "a piece that raised leaves the thread serving"


async def test_an_idle_worker_lets_its_thread_go_and_starts_another_when_asked():
    from shellforged.offload import DetachedWorker
    worker = DetachedWorker(keep_seconds=0.01)
    first = await worker.submit(threading.current_thread)
    first.join(2)
    assert not first.is_alive(), "no thread is held by a worker nobody asks"
    assert await worker.submit(lambda: 9) == 9
