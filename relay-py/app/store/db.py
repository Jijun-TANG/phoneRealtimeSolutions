"""The connection pool, the migrations, and the three shortcuts for running one statement."""

from __future__ import annotations

import logging
from pathlib import Path

import psycopg
from pgvector.psycopg import register_vector_async
from psycopg.rows import dict_row
from psycopg_pool import AsyncConnectionPool

from .. import config

log = logging.getLogger("relay.store")
MIGRATIONS = Path(__file__).resolve().parents[2] / "migrations"

pool: AsyncConnectionPool | None = None  # start() rebinds it: read it as db.pool, never import it by value


async def migrate(dsn: str | None = None) -> None:
    """Apply migrations/*.sql in filename order, each one once.

    A file and the row that records it are one transaction: a migration that fails leaves neither.

    `start` calls this before it opens the pool (the set of connections that all requests share), so it runs at each
    start of the relay and of a command, and usually finds nothing to do. `ensure_schema` in `tests/harness.py` calls it
    alone, for tests that start a relay as a process. It works on a connection of its own, which is closed at the end.
    The Rust relay never changes the tables: it looks into `schema_migrations` and does not start when the file it needs
    is missing there.

    Args:
        dsn (str | None): The database. None: config.DATABASE_URL.

    Raises:
        psycopg.Error: The database does not answer, or a migration does not apply.
    """
    async with await psycopg.AsyncConnection.connect(dsn or config.DATABASE_URL, autocommit=True) as conn:
        await conn.execute(
            "create table if not exists schema_migrations "
            "(filename text primary key, applied_at timestamptz not null default now())"
        )
        cur = await conn.execute("select filename from schema_migrations")
        applied = {row[0] for row in await cur.fetchall()}
        for path in sorted(MIGRATIONS.glob("*.sql")):
            if path.name in applied:
                continue
            async with conn.transaction():
                await conn.execute(path.read_text(encoding="utf-8"))
                await conn.execute("insert into schema_migrations (filename) values (%s)", (path.name,))
            log.info("applied migration %s", path.name)


async def start() -> None:
    """Apply the migrations, then open the pool.

    In this order: every pooled connection registers the `vector` type, which the first migration creates. A pooled
    connection commits each statement by itself, returns rows as dicts, and gives a statement 5 s at most.

    `store.start` calls this first and looks after the photo bucket next. Once it has returned, `_all`, `_one`, `_run`
    and the transactions of the other modules can borrow a connection from `pool`, ten at the same time at most; the
    eleventh waits until one comes back. Until then `pool` is None, and `lifespan` sees to it that no request comes in
    so early. The Rust relay has a pool of its own on the same database.
    """
    global pool
    await migrate()
    pool = AsyncConnectionPool(
        config.DATABASE_URL,
        min_size=1,
        max_size=10,
        open=False,
        configure=register_vector_async,
        kwargs={"autocommit": True, "row_factory": dict_row, "options": "-c statement_timeout=5000"},
    )
    await pool.open(wait=True)


async def stop() -> None:
    """Close the pool, if it was opened.

    `store.stop` calls this when the relay shuts down, or when a command has done its work or failed. In the relay
    `lifespan` has cancelled `embed_missing` just before, the one task that uses the pool for as long as the relay runs.
    From then on no statement can run in this process any more.
    """
    if pool is not None:
        await pool.close()


async def _all(sql: str, params: tuple = ()) -> list[dict]:
    """Run a statement and return all its rows.

    The modules beside this one use it for everything that is a list: the history, the search, the asks of a session. It
    borrows a connection from the pool for this one statement and gives it back at once, so two calls in a row are two
    round trips and never one transaction. What must happen as a whole, such as `finish_ask`, borrows a connection
    itself and keeps it to the end.

    Args:
        sql (str): The statement, with `%s` or `%(name)s` placeholders.
        params (tuple): Their values in order, or a dict for named ones.

    Returns:
        list[dict]: One dict per row, by column name. Empty when there is none.
    """
    async with pool.connection() as conn:
        cur = await conn.execute(sql, params)
        return await cur.fetchall()


async def _one(sql: str, params: tuple = ()) -> dict | None:
    """Run a statement and return its first row: a query for one row, or a write with `returning`.

    Most of what concerns a single row goes through here, from `get_user` for the token check to `precheck` for an ask.
    After a write with `returning`, None means that the condition of the statement did not hold. `consume_code` relies
    on that: of two requests with one code at the same moment, only one gets a row. The connection is back in the pool
    before the caller goes on, so nothing stays locked.

    Args:
        sql (str): The statement, with `%s` or `%(name)s` placeholders.
        params (tuple): Their values in order, or a dict for named ones.

    Returns:
        dict | None: The row, by column name. None when there is none.
    """
    async with pool.connection() as conn:
        cur = await conn.execute(sql, params)
        return await cur.fetchone()


async def _run(sql: str, params: tuple = ()) -> None:
    """Run a statement that returns nothing.

    Writes that have nothing to tell end here, such as `insert_ask` and `insert_attempt`. When it returns the change is
    there for everybody, because each statement is committed by itself. An error goes up to the caller; that of
    `insert_ask`, which runs as a task of its own, waits until `run_ask` comes back to that task.

    Args:
        sql (str): The statement, with `%s` placeholders.
        params (tuple): Their values in order.
    """
    async with pool.connection() as conn:
        await conn.execute(sql, params)
