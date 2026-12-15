"""Sessions and the user's history of them."""

from __future__ import annotations

from uuid import UUID

from psycopg.types.json import Jsonb

from .db import _all, _one, _run


async def create_session(user_id: UUID, device_label: str, subject: str | None, locale: str | None, meta: dict) -> dict:
    """Open a session for a user.

    The route `create_session` waits for this, because its reply carries the new id. For every ask `precheck` reads the
    row again: whose session it is, whether it has ended, and its subject. As long as the Rust relay answers the asks,
    it writes this row itself, with the `create_session` of `relay-rs/src/store.rs`.

    Args:
        user_id (UUID): Its owner.
        device_label (str): The device that opened it, as the history shows it.
        subject (str | None): What the questions are about. It goes into the prompt of every ask.
        locale (str | None): The language setting of the device.
        meta (dict): Anything else the client sent, kept as it came.

    Returns:
        dict: The new row's `id` and `started_at`.
    """
    return await _one(
        "insert into sessions (user_id, device_label, subject, locale, meta) values (%s, %s, %s, %s, %s) "
        "returning id, started_at",
        (user_id, device_label, subject, locale, Jsonb(meta)),
    )


async def get_session(session_id: UUID, user_id: UUID) -> dict | None:
    """Read one session of a user.

    The route `get_session` calls this before it reads the asks: when nothing comes back it answers 404, and
    `ask_results` is never called. The owner is part of the condition here, and nobody looks at it again afterwards.

    Args:
        session_id (UUID): The session.
        user_id (UUID): Who asks for it.

    Returns:
        dict | None: The session without its asks. None: there is none, or it belongs to another user.
    """
    return await _one(
        "select id, device_label, subject, locale, started_at, ended_at from sessions where id = %s and user_id = %s",
        (session_id, user_id),
    )


async def list_sessions(user_id: UUID, limit: int = 50) -> list[dict]:
    """List the user's history: the sessions with at least one ask, newest first.

    The app opens a session at every launch; one that was opened and never used is not history.

    The route `list_sessions` calls this for the History tab of the app. The numbers come from the view
    `session_summary`, a query stored in the database, which Postgres works out afresh for each call from `asks`,
    `questions` and `llm_calls`. Both relays write those tables, so the list is complete whichever of them has answered.
    An ask counts from its pending row on, before the model has answered it.

    Args:
        user_id (UUID): Whose history.
        limit (int): The most sessions to return.

    Returns:
        list[dict]: Each session with its totals (asks, questions, inside_deadline, median times, cost).
    """
    return await _all(
        "select id, device_label, subject, started_at, ended_at, asks, questions, inside_deadline, "
        "p50_ttfa_ms, p50_overhead_ms, cost_usd from session_summary where user_id = %s and asks > 0 "
        "order by started_at desc limit %s",
        (user_id, limit),
    )


async def end_session(session_id: UUID, user_id: UUID) -> dict | None:
    """End a session and sum it up. Ending it again keeps the first end time.

    The route `end_session` calls this. Two statements follow each other: the first closes the session, the second reads
    its totals from the view `session_summary`. From then on `create_ask` learns of the end through `precheck` and
    refuses a new ask. One that is running at that moment is still finished and stored, so the totals can grow
    afterwards.

    Args:
        session_id (UUID): The session.
        user_id (UUID): Who ends it.

    Returns:
        dict | None: The totals of the session. None: there is none, or it belongs to another user.
    """
    await _run(
        "update sessions set ended_at = coalesce(ended_at, now()) where id = %s and user_id = %s",
        (session_id, user_id),
    )
    return await _one(
        "select asks, questions, inside_deadline, p50_ttfa_ms, p50_overhead_ms, cost_usd "
        "from session_summary where id = %s and user_id = %s",
        (session_id, user_id),
    )
