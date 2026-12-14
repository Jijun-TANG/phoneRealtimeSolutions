"""Sessions and the user's history of them."""

from __future__ import annotations

from uuid import UUID

from psycopg.types.json import Jsonb

from .db import _all, _one, _run


async def create_session(user_id: UUID, device_label: str, subject: str | None, locale: str | None, meta: dict) -> dict:
    """Open a session for a user.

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
