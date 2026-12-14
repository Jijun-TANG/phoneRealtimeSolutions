"""The asks being answered right now, by Idempotency-Key."""

from __future__ import annotations

import asyncio
import json
from collections.abc import AsyncIterator
from uuid import UUID


class Flight:
    """One ask in flight: its SSE events so far, replayable to any request with the same key from the same user."""

    def __init__(self, user_id: UUID) -> None:
        """Start without an event.

        Args:
            user_id (UUID): Who starts it. The key is theirs as long as it runs.
        """
        self.user_id = user_id
        self.decided = asyncio.Event()  # set once the request that opened this flight knows whether it may have the key
        self.refused = False  # it may not: the flight never took off
        self.events: list[tuple[str, dict]] = []
        self.done = False
        self.cond = asyncio.Condition()

    async def emit(self, name: str, data: dict) -> None:
        """Add an event and wake every stream of this ask.

        Args:
            name (str): accepted | answer | timeout | review | done.
            data (dict): The event's fields, as BUILD_PLAN §6.3 lists them.
        """
        async with self.cond:
            self.events.append((name, data))
            self.cond.notify_all()

    async def finish(self) -> None:
        """Say that no event follows: every stream ends once it has sent what is left."""
        async with self.cond:
            self.done = True
            self.cond.notify_all()

    async def stream(self) -> AsyncIterator[str]:
        """Send the events to one phone, from the first one, however late it joins.

        Yields:
            str: One event in the text/event-stream format.
        """
        sent = 0
        while True:
            async with self.cond:
                await self.cond.wait_for(lambda: sent < len(self.events) or self.done)  # noqa: B023 (awaited here)
                batch, finished = self.events[sent:], self.done
            sent += len(batch)
            for name, data in batch:
                yield f"event: {name}\ndata: {json.dumps(data, ensure_ascii=False, default=str)}\n\n"
            if finished:
                return


async def running(key: UUID) -> Flight | None:
    """Find the ask that runs under a key, whoever started it.

    A request puts its flight under the key first, then reads whose key it is (store.asks.precheck). Those that come
    meanwhile wait for that round trip: they must neither join a flight that is then refused, nor be refused because
    of one.

    Args:
        key (UUID): The Idempotency-Key.

    Returns:
        Flight | None: None: nothing runs, and the caller may put its own flight there if it does not await before.
    """
    while (flight := INFLIGHT.get(key)) is not None:
        await flight.decided.wait()
        if not flight.refused:
            return flight
    return None


def leave(key: UUID, flight: Flight) -> None:
    """Take a flight away from its key. The key may stand for the next run of the same ask already: that one stays.

    Args:
        key (UUID): The Idempotency-Key.
        flight (Flight): The one that has ended, or was refused.
    """
    if INFLIGHT.get(key) is flight:
        del INFLIGHT[key]


INFLIGHT: dict[UUID, Flight] = {}
# ponytail: in-memory in-flight map, so one uvicorn worker only. Move to a pending-row lock
# (SELECT ... FOR UPDATE SKIP LOCKED) plus LISTEN/NOTIFY if the relay ever runs several workers.
