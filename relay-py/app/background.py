"""Background tasks. asyncio itself keeps no reference to a task: whoever starts one must."""

from __future__ import annotations

import asyncio
from collections.abc import Coroutine
from typing import Any

_tasks: set[asyncio.Task] = set()


def spawn(coro: Coroutine[Any, Any, Any]) -> asyncio.Task:
    """Run a coroutine in the background and keep a reference until it ends.

    Args:
        coro (Coroutine[Any, Any, Any]): What to run.

    Returns:
        asyncio.Task: The running task, for a caller that waits for it or cancels it.
    """
    task = asyncio.create_task(coro)
    _tasks.add(task)
    task.add_done_callback(_tasks.discard)
    return task
