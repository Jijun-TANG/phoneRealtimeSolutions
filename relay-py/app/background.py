"""Background tasks. asyncio itself keeps no reference to a task: whoever starts one must."""

from __future__ import annotations

import asyncio
from collections.abc import Coroutine
from typing import Any

_tasks: set[asyncio.Task] = set()


def spawn(coro: Coroutine[Any, Any, Any]) -> asyncio.Task:
    """Run a coroutine in the background and keep a reference until it ends.

    Whatever must go on after a reply, or beside other work, starts here. `create_ask` hands over `run_ask` or `replay`,
    `run_ask` hands over its pending row, its deadline and the upload of the photos, and `lifespan` hands over
    `embed_missing`, which runs as long as the relay. The new task shares the event loop (the one thread on which all
    requests take turns) with its caller, and gets its first turn when the caller next waits for something. `run_ask`
    comes back to some of its tasks and waits for their result; the route `delete` never looks at `_sweep_later` again.
    When the relay stops, uvicorn waits for the background tasks of a reply, but not for these.

    Args:
        coro (Coroutine[Any, Any, Any]): What to run.

    Returns:
        asyncio.Task: The running task, for a caller that waits for it or cancels it.
    """
    task = asyncio.create_task(coro)
    _tasks.add(task)
    task.add_done_callback(_tasks.discard)
    return task
