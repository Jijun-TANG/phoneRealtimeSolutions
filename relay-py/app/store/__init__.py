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

    `lifespan` calls this when the relay starts, after `config.check`, and so does the `main` of `app.account`, of
    `app.pair` and of `app.purge`, each in its own process. `db.start` applies the migrations before it opens the pool,
    so a command can be the first to build the tables; `ensure_bucket` runs on a thread afterwards. On a new database
    the Rust relay waits for this: it checks the migrations and refuses to start without them.
    """
    await db.start()
    await asyncio.to_thread(photos.ensure_bucket)


async def stop() -> None:
    """Close the connection pool.

    `lifespan` calls this as the last step of a shutdown, after the task of `embed_missing` is cancelled, and every
    command of `app.account`, `app.pair` and `app.purge` calls it in its `finally`, so the connections close even after
    a `SystemExit`. It hands over to `db.stop`, which closes the pool if it was ever opened.
    """
    await db.stop()
