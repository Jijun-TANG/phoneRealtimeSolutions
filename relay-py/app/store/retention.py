"""What app.purge deletes: old sessions with their photos, and codes nobody can use any more."""

from __future__ import annotations

from uuid import UUID

from .. import photos
from . import db
from .db import _all, _run


async def sessions_older_than(days: int) -> list[UUID]:
    """List the sessions of all users that started more than this many days ago.

    Args:
        days (int): RETENTION_DAYS, or what the command line says.

    Returns:
        list[UUID]: Their ids.
    """
    rows = await _all("select id from sessions where started_at < now() - make_interval(days => %s)", (days,))
    return [r["id"] for r in rows]


async def delete_session(session_id: UUID) -> None:
    """Delete a session, everything asked in it, then its photos.

    When the photo store fails, its error is raised and the photos stay, with no row left to find them by.

    Args:
        session_id (UUID): The session. One that does not exist is no error.
    """
    await _run("delete from sessions where id = %s", (session_id,))  # asks, llm_calls, questions, attempts cascade
    await photos.delete_photos([session_id])


async def delete_expired_codes() -> int:
    """Delete the one-time codes that expired more than a day ago, used or not.

    Returns:
        int: How many there were.
    """
    async with db.pool.connection() as conn:
        cur = await conn.execute("delete from auth_codes where expires_at < now() - interval '1 day'")
        return cur.rowcount
