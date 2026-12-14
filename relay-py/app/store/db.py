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
    """Close the pool, if it was opened."""
    if pool is not None:
        await pool.close()


async def _all(sql: str, params: tuple = ()) -> list[dict]:
    """Run a statement and return all its rows.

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

    Args:
        sql (str): The statement, with `%s` placeholders.
        params (tuple): Their values in order.
    """
    async with pool.connection() as conn:
        await conn.execute(sql, params)
