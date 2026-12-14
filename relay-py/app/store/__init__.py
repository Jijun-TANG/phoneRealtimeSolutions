"""Storage: every SQL statement of this relay, one module per subject.

Callers name the subject: `store.sessions.create_session(...)`. The three helpers of db.py with an
underscore (`_all`, `_one`, `_run`) stay inside this package: no other code holds SQL.
The photos themselves are in photos.py, the embedding model in embeddings.py.
"""

from __future__ import annotations

import asyncio

from .. import photos
from . import accounts, asks, codes, db, passkeys, questions, retention, sessions

__all__ = ["accounts", "asks", "codes", "passkeys", "questions", "retention", "sessions", "start", "stop"]


async def start() -> None:
    """Make the storage ready: migrations applied, connection pool open, photo bucket there.

    No error is caught: without the database and the photo store, neither the relay nor a command starts.
    """
    await db.start()
    await asyncio.to_thread(photos.ensure_bucket)


async def stop() -> None:
    """Close the connection pool."""
    await db.stop()
