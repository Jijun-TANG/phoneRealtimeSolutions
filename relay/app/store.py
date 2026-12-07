"""Storage: Postgres (all SQL lives here), the S3 photo store, and embeddings."""
from __future__ import annotations

import asyncio
import hashlib
import logging
import math
import re
from pathlib import Path
from uuid import UUID

import boto3
import psycopg
from botocore.config import Config as BotoConfig
from botocore.exceptions import ClientError
from pgvector.psycopg import register_vector_async
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from psycopg_pool import AsyncConnectionPool

from . import config

log = logging.getLogger("relay.store")
MIGRATIONS = Path(__file__).resolve().parents[1] / "migrations"

pool: AsyncConnectionPool | None = None

# ------------------------------------------------------------------ lifecycle, migrations


async def migrate(dsn: str | None = None) -> None:
    """Apply migrations/*.sql in filename order, once each."""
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
    await asyncio.to_thread(ensure_bucket)


async def stop() -> None:
    if pool is not None:
        await pool.close()


async def _all(sql: str, params: tuple = ()) -> list[dict]:
    async with pool.connection() as conn:
        cur = await conn.execute(sql, params)
        return await cur.fetchall()


async def _one(sql: str, params: tuple = ()) -> dict | None:
    async with pool.connection() as conn:
        cur = await conn.execute(sql, params)
        return await cur.fetchone()


async def _run(sql: str, params: tuple = ()) -> None:
    async with pool.connection() as conn:
        await conn.execute(sql, params)


# --------------------------------------------------------------------------------- users


async def get_user(user_id: UUID) -> dict | None:
    return await _one("select id, name, token_version, revoked_at from users where id = %s", (user_id,))


async def upsert_user(name: str) -> dict:
    return await _one(
        "insert into users (name) values (%s) "
        "on conflict (name) do update set revoked_at = null "
        "returning id, name, token_version",
        (name,),
    )


async def revoke_user(name: str) -> dict | None:
    """Invalidate every token of this user by bumping the version that is signed into it."""
    return await _one(
        "update users set token_version = token_version + 1 where name = %s returning id, name, token_version",
        (name,),
    )


# ------------------------------------------------------------------------------ sessions


async def create_session(user_id: UUID, device_label: str, subject: str | None, locale: str | None, meta: dict) -> dict:
    return await _one(
        "insert into sessions (user_id, device_label, subject, locale, meta) values (%s, %s, %s, %s, %s) "
        "returning id, started_at",
        (user_id, device_label, subject, locale, Jsonb(meta)),
    )


async def get_session(session_id: UUID, user_id: UUID) -> dict | None:
    return await _one(
        "select id, device_label, subject, locale, started_at, ended_at from sessions where id = %s and user_id = %s",
        (session_id, user_id),
    )


async def list_sessions(user_id: UUID, limit: int = 50) -> list[dict]:
    return await _all(
        "select id, device_label, subject, started_at, ended_at, asks, questions, inside_deadline, "
        "p50_ttfa_ms, p50_overhead_ms, cost_usd from session_summary where user_id = %s "
        "order by started_at desc limit %s",
        (user_id, limit),
    )


async def end_session(session_id: UUID, user_id: UUID) -> dict | None:
    await _run(
        "update sessions set ended_at = coalesce(ended_at, now()) where id = %s and user_id = %s",
        (session_id, user_id),
    )
    return await _one(
        "select asks, questions, inside_deadline, p50_ttfa_ms, p50_overhead_ms, cost_usd "
        "from session_summary where id = %s and user_id = %s",
        (session_id, user_id),
    )


async def precheck(session_id: UUID, user_id: UUID, client_id: UUID) -> tuple[dict | None, dict | None]:
    """One round trip before the model call: the session, and any ask already stored under this key."""
    row = await _one(
        "select (select row_to_json(s) from (select id, subject, ended_at from sessions "
        "         where id = %s and user_id = %s) s) as session, "
        "       (select row_to_json(a) from (select a.id, a.status, s.user_id from asks a "
        "         join sessions s on s.id = a.session_id where a.client_id = %s) a) as ask",
        (session_id, user_id, client_id),
    )
    return row["session"], row["ask"]


# ---------------------------------------------------------------------------------- asks


async def insert_ask(ask_id: UUID, session_id: UUID, client_id: UUID, deadline_s: float, note: str | None,
                     images: list[dict], client_prep_ms: int | None, overhead_ms: int, model: str,
                     pre_model_us: int | None = None) -> None:
    """The pending row. A retry after a crash reuses the row of the same key."""
    await _run(
        "insert into asks (id, session_id, client_id, deadline_s, note, images, client_prep_ms, overhead_ms, "
        "  model, pre_model_us) "
        "values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s) "
        "on conflict (client_id) do update set images = excluded.images, overhead_ms = excluded.overhead_ms, "
        "  model = excluded.model, pre_model_us = excluded.pre_model_us, created_at = now()",
        (ask_id, session_id, client_id, deadline_s, note, Jsonb(images), client_prep_ms, overhead_ms, model,
         pre_model_us),
    )


async def finish_ask(*, client_id: UUID, session_id: UUID, user_id: UUID, status: str, issues: list[str],
                     ttfa_ms: int | None, total_ms: int, model: str, call: dict, questions: list[dict],
                     images: list[dict]) -> UUID:
    """One transaction: the llm_calls row (always), the questions, the photos and the ask's final state."""
    async with pool.connection() as conn, conn.transaction():
        cur = await conn.execute(
            "update asks set status = %s, issues = %s, ttfa_ms = %s, total_ms = %s, model = %s, images = %s, "
            "answered_at = now() where client_id = %s returning id",
            (status, Jsonb(issues), ttfa_ms, total_ms, model, Jsonb(images), client_id),
        )
        ask_id = (await cur.fetchone())["id"]
        await conn.execute("delete from questions where ask_id = %s", (ask_id,))  # a re-run replaces them
        await conn.execute(
            "insert into llm_calls (ask_id, provider, model, effort, status, ttfa_ms, latency_ms, "
            "input_tokens, output_tokens, cost_usd, error) values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
            (ask_id, call["provider"], call["model"], call["effort"], call["status"], call["ttfa_ms"],
             call["latency_ms"], call["input_tokens"], call["output_tokens"], call["cost_usd"], call["error"]),
        )
        for q in questions:
            await conn.execute(
                "insert into questions (id, ask_id, session_id, user_id, idx, kind, lang, question_text, choices, "
                "answer, answer_text, accepted, explanation, confidence) "
                "values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
                (q["id"], ask_id, session_id, user_id, q["index"], q["kind"], q["lang"], q["question_text"],
                 Jsonb(q["choices"]), q["answer"], q["answer_text"], Jsonb(q["accepted"]), q["explanation"],
                 q["confidence"]),
            )
        return ask_id


_QUESTION_COLUMNS = (
    "q.id, q.idx as index, q.kind, q.lang, q.question_text, q.choices, q.answer, q.answer_text, "
    "q.accepted, q.explanation, q.confidence"
)
_ASK_COLUMNS = (
    "a.id as ask_id, a.status, a.deadline_s, a.ttfa_ms, a.total_ms, a.overhead_ms, a.model, a.issues, a.created_at"
)


async def ask_results(*, session_id: UUID | None = None, ask_id: UUID | None = None) -> list[dict]:
    """Stored asks with their questions, oldest first (the AskResult shape of the API)."""
    where, param = ("a.session_id = %s", session_id) if session_id else ("a.id = %s", ask_id)
    asks = await _all(f"select {_ASK_COLUMNS} from asks a where {where} order by a.created_at", (param,))
    if not asks:
        return []
    rows = await _all(
        f"select q.ask_id, {_QUESTION_COLUMNS} from questions q where q.ask_id = any(%s) order by q.idx",
        ([a["ask_id"] for a in asks],),
    )
    by_ask: dict[UUID, list[dict]] = {}
    for row in rows:
        by_ask.setdefault(row.pop("ask_id"), []).append(row)
    for ask in asks:
        ask["questions"] = by_ask.get(ask["ask_id"], [])
    return asks


# ------------------------------------------------------------------ questions, practice


async def get_question(question_id: UUID, user_id: UUID) -> dict | None:
    scope = "" if config.PRACTICE_SCOPE == "all" else "and q.user_id = %(user)s"
    return await _one(
        f"select {_QUESTION_COLUMNS}, a.images from questions q join asks a on a.id = q.ask_id "
        f"where q.id = %(id)s {scope}",
        {"id": question_id, "user": user_id},
    )


async def next_question(user_id: UUID, lang: str, kind: str) -> dict | None:
    """Never practised first, then last answered wrong, then least practised."""
    scope = "" if config.PRACTICE_SCOPE == "all" else "and q.user_id = %(user)s"
    return await _one(
        "select q.id, q.kind, q.lang, q.question_text, q.choices "
        "from questions q left join lateral ("
        "  select count(*) as n, (array_agg(t.correct order by t.created_at desc))[1] as last_correct "
        "  from attempts t where t.question_id = q.id and t.user_id = %(user)s) t on true "
        f"where q.question_text <> '' {scope} "
        "  and (%(lang)s = 'any' or q.lang = %(lang)s) and (%(kind)s = 'any' or q.kind = %(kind)s) "
        "order by (t.n = 0) desc, (t.last_correct is false) desc, t.n asc, random() limit 1",
        {"user": user_id, "lang": lang, "kind": kind},
    )


async def insert_attempt(user_id: UUID, question_id: UUID, given: str, correct: bool,
                         elapsed_ms: int | None, deadline_s: float | None) -> None:
    await _run(
        "insert into attempts (user_id, question_id, given, correct, elapsed_ms, deadline_s) "
        "values (%s, %s, %s, %s, %s, %s)",
        (user_id, question_id, given, correct, elapsed_ms, deadline_s),
    )


async def practice_stats(user_id: UUID) -> dict:
    scope = "" if config.PRACTICE_SCOPE == "all" else "where user_id = %(user)s"
    return await _one(
        "select (select count(*) from attempts where user_id = %(user)s) as attempts, "
        "       (select count(*) from attempts where user_id = %(user)s and correct) as correct, "
        f"      (select count(*) from questions {scope}) as questions",
        {"user": user_id},
    )


async def recent_questions(user_id: UUID, limit: int = 100) -> list[dict]:
    return await _all(
        f"select {_QUESTION_COLUMNS}, q.created_at from questions q where q.user_id = %s "
        "order by q.created_at desc limit %s",
        (user_id, limit),
    )


async def search(user_id: UUID, vector: list[float], k: int) -> list[dict]:
    literal = "[" + ",".join(f"{x:.6f}" for x in vector) + "]"
    return await _all(
        "select q.id, q.kind, q.lang, q.question_text, q.answer, q.answer_text, q.explanation, q.created_at, "
        "       1 - (q.embedding <=> %(v)s::vector) as similarity "
        "from questions q where q.user_id = %(user)s and q.embedding is not null "
        "order by q.embedding <=> %(v)s::vector limit %(k)s",
        {"v": literal, "user": user_id, "k": k},
    )


# ------------------------------------------------------------------------------ retention


async def sessions_older_than(days: int) -> list[UUID]:
    rows = await _all("select id from sessions where started_at < now() - make_interval(days => %s)", (days,))
    return [r["id"] for r in rows]


async def delete_session(session_id: UUID) -> None:
    await _run("delete from sessions where id = %s", (session_id,))  # asks, questions, attempts cascade
    await asyncio.to_thread(delete_prefix, f"sessions/{session_id}/")


# ------------------------------------------------------------------------- S3 photo store

_s3 = None


def s3():
    """One boto3 client (its calls are thread-safe). Any S3-compatible server works."""
    global _s3
    if _s3 is None:
        _s3 = boto3.client(
            "s3",
            endpoint_url=config.S3_ENDPOINT,
            aws_access_key_id=config.S3_ACCESS_KEY,
            aws_secret_access_key=config.S3_SECRET_KEY,
            region_name="us-east-1",
            config=BotoConfig(signature_version="s3v4", s3={"addressing_style": "path"},
                              connect_timeout=3, read_timeout=10, retries={"max_attempts": 2}),
        )
    return _s3


def ensure_bucket() -> None:
    try:
        s3().head_bucket(Bucket=config.S3_BUCKET)
    except ClientError:
        s3().create_bucket(Bucket=config.S3_BUCKET)
        log.info("created bucket %s", config.S3_BUCKET)


def image_key(session_id: UUID, ask_id: UUID, page: int) -> str:
    return f"sessions/{session_id}/{ask_id}-{page}.jpg"


async def put_images(session_id: UUID, ask_id: UUID, images: list[bytes]) -> list[dict]:
    """Store the photos. Returns [{page, key, sha256, bytes}] for asks.images."""

    def put() -> list[dict]:
        out = []
        for page, data in enumerate(images, 1):
            key = image_key(session_id, ask_id, page)
            s3().put_object(Bucket=config.S3_BUCKET, Key=key, Body=data, ContentType="image/jpeg")
            out.append({"page": page, "key": key, "sha256": hashlib.sha256(data).hexdigest(), "bytes": len(data)})
        return out

    return await asyncio.to_thread(put)


async def get_image(key: str) -> bytes:
    def get() -> bytes:
        return s3().get_object(Bucket=config.S3_BUCKET, Key=key)["Body"].read()

    return await asyncio.to_thread(get)


def delete_prefix(prefix: str) -> int:
    client, deleted = s3(), 0
    for page in client.get_paginator("list_objects_v2").paginate(Bucket=config.S3_BUCKET, Prefix=prefix):
        for obj in page.get("Contents", []):
            client.delete_object(Bucket=config.S3_BUCKET, Key=obj["Key"])
            deleted += 1
    return deleted


# ----------------------------------------------------------------------------- embeddings

_embedder = None


def _fake_embed(text: str) -> list[float]:
    """Deterministic bag-of-words vector for tests (EMBED_MODEL=fake). No model download."""
    vec = [0.0] * config.EMBED_DIM
    for word in re.findall(r"\w+", text.casefold()):
        vec[int(hashlib.md5(word.encode()).hexdigest(), 16) % config.EMBED_DIM] += 1.0
    norm = math.sqrt(sum(x * x for x in vec)) or 1.0
    return [x / norm for x in vec]


def _embed_sync(texts: list[str]) -> list[list[float]]:
    global _embedder
    if config.EMBED_MODEL == "fake":
        return [_fake_embed(t) for t in texts]
    if _embedder is None:
        from fastembed import TextEmbedding  # imported late: loading the model takes a moment

        _embedder = TextEmbedding(config.EMBED_MODEL)
    return [vector.tolist() for vector in _embedder.embed(texts)]


async def embed(texts: list[str]) -> list[list[float]]:
    return await asyncio.to_thread(_embed_sync, texts)


async def embed_questions(rows: list[tuple[UUID, str]]) -> None:
    """Fill questions.embedding. Best effort: failures leave NULL for the next backfill."""
    rows = [(qid, text) for qid, text in rows if text.strip()]
    if not rows:
        return
    try:
        vectors = await embed([text for _, text in rows])
        async with pool.connection() as conn:
            for (qid, _), vector in zip(rows, vectors):
                literal = "[" + ",".join(f"{x:.6f}" for x in vector) + "]"
                await conn.execute("update questions set embedding = %s::vector where id = %s", (literal, qid))
    except Exception:
        log.exception("embedding failed for %d question(s)", len(rows))


async def backfill_embeddings() -> None:
    # ponytail: scans questions for missing embeddings. Add a partial index (where embedding is
    # null) if the table grows past what a scan every EMBED_EVERY_S can afford.
    rows = await _all(
        "select id, question_text from questions where embedding is null and btrim(question_text) <> '' "
        "order by created_at desc limit 500")
    if rows:
        log.info("backfilling %d embedding(s)", len(rows))
        await embed_questions([(r["id"], r["question_text"]) for r in rows])
