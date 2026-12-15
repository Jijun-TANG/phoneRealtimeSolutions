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

        `create_ask` makes a flight when `running` has found none, and puts it into `INFLIGHT` in the same statement. At
        that moment nobody knows yet whether the key may be used: `precheck` has to say so, and until `decided` is set,
        other requests with the key wait in `running`. `cond` is a lock with a waiting room, one for each flight, so one
        ask never waits for another. A settled ask gets a flight too, which `replay` then fills from the database.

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

        `run_ask` and `replay` call this for every event, always after `create_ask` has made the flight and opened the
        reply to the phone. Each `stream` that waits on the same condition wakes up and sends the event on. One writer
        and any number of readers share the event loop, so the events keep their order.

        Args:
            name (str): accepted | answer | timeout | review | done.
            data (dict): The event's fields, as BUILD_PLAN §6.3 lists them.
        """
        async with self.cond:
            self.events.append((name, data))
            self.cond.notify_all()

    async def finish(self) -> None:
        """Say that no event follows: every stream ends once it has sent what is left.

        `run_ask` and `replay` call this in their `finally` block, so it happens even when the ask has broken off. With
        each `stream` the reply to its phone closes as well; without this call the phones would wait for events that
        nobody writes any more. As a rule `leave` has taken the flight from its key by then, so nobody new can join it.
        A request that joined just before still gets everything, because the list of events stays.
        """
        async with self.cond:
            self.done = True
            self.cond.notify_all()

    async def stream(self) -> AsyncIterator[str]:
        """Send the events to one phone, from the first one, however late it joins.

        `create_ask` gives this to the reply, for the request that started the ask and for each one that joined it. Each
        of them counts for itself what it has sent, so a slow phone holds up neither `run_ask` nor another phone. The
        lock of `cond` is held only to look for new events, never while they are sent. When a phone hangs up, only its
        own stream ends, because `run_ask` is a task of its own. In the app, `SSEParser` takes the text apart again.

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

    `create_ask` calls this right after the photos have been checked, and before it makes a flight of its own. If
    something comes back, the phone simply reads that flight. If not, `create_ask` puts its own flight into `INFLIGHT`
    in the same breath: there is no `await` in between, so two requests with one key can never both start an ask. All of
    this happens on one event loop, which is why no lock is needed.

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

    `run_ask` and `replay` call this right before they send `done`: a phone that asks again at once then finds what the
    database says, and not a flight that is over. `create_ask` calls it when it has to refuse the request after all, and
    those who wait in `running` look at the key again. `run_ask` calls it once more at its very end, in case it broke
    off before the first time. There is no `await` in it, so on the one event loop (the thread on which all requests
    take turns) nothing can happen between the look and the removal.

    Args:
        key (UUID): The Idempotency-Key.
        flight (Flight): The one that has ended, or was refused.
    """
    if INFLIGHT.get(key) is flight:
        del INFLIGHT[key]


INFLIGHT: dict[UUID, Flight] = {}
# ponytail: in-memory in-flight map, so one uvicorn worker only. Move to a pending-row lock
# (SELECT ... FOR UPDATE SKIP LOCKED) plus LISTEN/NOTIFY if the relay ever runs several workers.
