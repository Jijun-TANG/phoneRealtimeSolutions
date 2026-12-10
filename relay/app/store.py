"""Storage: Postgres (all SQL lives here), the S3 photo store, and embeddings."""
from __future__ import annotations

import asyncio
import hashlib
import logging
import math
import re
from pathlib import Path
from uuid import UUID, uuid4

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


# ------------------------------------------------------------------------------ accounts

_ACCOUNT_COLUMNS = (
    "u.id, u.name, u.email, u.display_name, u.password_hash, u.token_version, u.revoked_at, u.created_at, "
    "array(select i.provider from identities i where i.user_id = u.id) as providers"
)
# ONE statement: of two requests that bring the same code, exactly one gets a row back.
_CONSUME_CODE = (
    "update auth_codes set used_at = now() where code_hash = %s and kind = %s and used_at is null "
    "and expires_at > now() returning email, user_id, challenge"
)


async def account(*, user_id: UUID | None = None, email: str | None = None,
                  identity: tuple[str, str] | None = None) -> dict | None:
    """A user as the account routes need it, found by id, by email or by (provider, subject):
    the row, its providers and its passkeys. It holds the password hash: never pass it on."""
    if identity is not None:
        where, params = "u.id = (select user_id from identities where provider = %s and subject = %s)", identity
    elif email is not None:
        where, params = "u.email = %s", (email,)
    else:
        where, params = "u.id = %s", (user_id,)
    async with pool.connection() as conn:
        cur = await conn.execute(f"select {_ACCOUNT_COLUMNS} from users u where {where}", params)
        row = await cur.fetchone()
        if row is not None:
            cur = await conn.execute(
                "select credential_id, name, created_at, last_used_at from passkeys where user_id = %s "
                "order by created_at, credential_id", (row["id"],))
            row["passkeys"] = await cur.fetchall()
    return row


async def list_users() -> list[dict]:
    """Every user, oldest first: accounts and the users made by app.pair. For the command line."""
    return await _all(
        f"select {_ACCOUNT_COLUMNS}, (select count(*) from passkeys p where p.user_id = u.id) as passkeys "
        "from users u order by u.created_at, u.name")


async def insert_code(code_hash: str, kind: str, ttl_s: float, *, email: str | None = None,
                      user_id: UUID | None = None, challenge: str | None = None) -> None:
    """A one-time code, stored hashed. kind: invite | reset | app."""
    await _run(
        "insert into auth_codes (code_hash, kind, email, user_id, challenge, expires_at) "
        "values (%s, %s, %s, %s, %s, now() + make_interval(secs => %s))",
        (code_hash, kind, email, user_id, challenge, float(ttl_s)),
    )


async def find_code(code_hash: str, kind: str) -> dict | None:
    """Look at an unused, unexpired code without consuming it: the cheap check before a password is hashed."""
    return await _one(
        "select email from auth_codes where code_hash = %s and kind = %s and used_at is null and expires_at > now()",
        (code_hash, kind),
    )


async def consume_code(code_hash: str, kind: str) -> dict | None:
    """Use a one-time code up: its row (email, user_id, challenge) exactly once, None from then on
    and for a code that is unknown or expired."""
    return await _one(_CONSUME_CODE, (code_hash, kind))


async def create_account(*, email: str | None, display_name: str | None, password_hash: str | None,
                         invite_hash: str, identity: tuple[str, str] | None = None) -> UUID | str:
    """One transaction: the invite is consumed and the account written, or neither, so a signup
    that fails does not burn the invite. Returns the new user's id, or what refused it: 'invite'
    (used, expired, or bound to another email), 'email' (in use), 'identity' (it has an account)."""
    user_id, refused = uuid4(), ""
    async with pool.connection() as conn:
        async with conn.transaction():
            code = await (await conn.execute(_CONSUME_CODE, (invite_hash, "invite"))).fetchone()
            if code is None or code["email"] not in (None, email):
                refused = "invite"
            # users.name is what both relays log, so never the email. ponytail: 8 hex of the id;
            # two accounts sharing them is a unique violation (a 500, nothing written): retry with
            # a new id if a relay ever holds enough accounts to see one.
            # "on conflict do nothing", here and below: no unique-violation text with an email in the logs.
            elif not await (await conn.execute(
                    "insert into users (id, name, email, display_name, password_hash) values (%s, %s, %s, %s, %s) "
                    "on conflict (email) where email is not null do nothing returning id",
                    (user_id, f"acct-{user_id.hex[:8]}", email, display_name, password_hash))).fetchone():
                refused = "email"
            elif identity is not None and not await (await conn.execute(
                    "insert into identities (provider, subject, user_id) values (%s, %s, %s) "
                    "on conflict do nothing returning user_id", (*identity, user_id))).fetchone():
                refused = "identity"
            if refused:
                raise psycopg.Rollback
    return refused or user_id


async def reset_password(code_hash: str, email: str, password_hash: str) -> UUID | str:
    """One transaction: the reset code is consumed, the password set, and every token, every
    passkey and every other reset code of this email dies, or nothing changes. Returns the
    user's id, or what refused it: 'code' (used, expired, for another email, or the account is
    gone) | 'disabled'."""
    refused, user = "", None
    async with pool.connection() as conn:
        async with conn.transaction():
            code = await (await conn.execute(_CONSUME_CODE, (code_hash, "reset"))).fetchone()
            if code is not None and code["email"] == email:
                user = await (await conn.execute(
                    "update users set password_hash = %s, token_version = token_version + 1 where email = %s "
                    "returning id, revoked_at", (password_hash, email))).fetchone()
            if user is None:
                refused = "code"
            elif user["revoked_at"] is not None:
                refused = "disabled"
            else:
                await conn.execute(
                    "update auth_codes set used_at = now() where kind = 'reset' and email = %s and used_at is null",
                    (email,))
                # A passkey was let in by the password that is being replaced. Whoever knew that
                # password (someone who made the account under another person's address, or read
                # the password on the way) must not keep a way in after the owner's reset.
                await conn.execute("delete from passkeys where user_id = %s", (user["id"],))
            if refused:
                raise psycopg.Rollback
    return refused or user["id"]


async def set_password(user_id: UUID, old_hash: str, new_hash: str, *, bump: bool) -> bool:
    """Replace a password hash, only if it still is the one that was just checked (False: it is
    not). bump: every token of the user dies with the old password."""
    row = await _one(
        "update users set password_hash = %s, token_version = token_version + %s "
        "where id = %s and password_hash = %s returning id",
        (new_hash, int(bump), user_id, old_hash),
    )
    return row is not None


async def bump_token_version(user_id: UUID) -> None:
    """Every token of this user dies. users.forget(user_id) makes that true at once on this relay."""
    await _run("update users set token_version = token_version + 1 where id = %s", (user_id,))


async def rename_account(user_id: UUID, display_name: str) -> None:
    await _run("update users set display_name = %s where id = %s", (display_name, user_id))


async def set_disabled(email: str | None, name: str, disabled: bool) -> dict | None:
    """Disable (sign-in refused, every token dead) or enable the user with this email, else the
    one with this name. None: there is no such user."""
    return await _one(
        "update users set revoked_at = case when %(off)s then now() end, "
        "  token_version = token_version + %(off)s::int "
        "where id = coalesce((select id from users where email = %(email)s), (select id from users where name = %(name)s)) "
        "returning id, name, email",
        {"off": disabled, "email": email, "name": name},
    )


async def delete_user(user_id: UUID) -> list[UUID]:
    """Delete a user. Sessions, asks, questions, attempts, identities, passkeys and app codes go
    with the row. Returns the ids of its sessions: their photos are still in S3 (delete_photos)."""
    async with pool.connection() as conn, conn.transaction():
        # The row lock: no session of this user can be created between the list and the delete.
        await conn.execute("select 1 from users where id = %s for update", (user_id,))
        cur = await conn.execute("select id from sessions where user_id = %s", (user_id,))
        sessions = [row["id"] for row in await cur.fetchall()]
        # Reset codes hang on the email, not on the row: one that outlived the account would
        # open the next account made with the same address.
        await conn.execute(
            "delete from auth_codes where kind = 'reset' and email = (select email from users where id = %s)", (user_id,))
        await conn.execute("delete from users where id = %s", (user_id,))
    return sessions


async def expire_app_codes(user_id: UUID) -> None:
    """Signing out everywhere (rotate, a new password): the user's app codes not yet exchanged die too."""
    await _run("update auth_codes set used_at = now() where kind = 'app' and user_id = %s and used_at is null", (user_id,))


async def passkey(credential_id: str) -> dict | None:
    """A stored passkey with what an assertion is checked against."""
    if "\x00" in credential_id:  # no text column holds a NUL: Postgres refuses the query itself
        return None
    return await _one(
        "select credential_id, user_id, rp_id, public_key, alg, sign_count from passkeys where credential_id = %s",
        (credential_id,),
    )


async def insert_passkey(user_id: UUID, credential_id: str, rp_id: str, public_key: bytes, alg: int,
                         sign_count: int, name: str, limit: int) -> str:
    """Add a passkey to a user: 'ok', or what refused it: 'exists' (this credential is already
    registered, here or on another account) | 'too_many' (the user has `limit`) | 'gone' (no such user)."""
    async with pool.connection() as conn, conn.transaction():
        # The row lock: two additions at once count each other.
        cur = await conn.execute("select 1 from users where id = %s for update", (user_id,))
        if await cur.fetchone() is None:
            return "gone"
        cur = await conn.execute("select count(*) as n from passkeys where user_id = %s", (user_id,))
        if (await cur.fetchone())["n"] >= limit:
            return "too_many"
        cur = await conn.execute(
            "insert into passkeys (credential_id, user_id, rp_id, public_key, alg, sign_count, name) "
            "values (%s, %s, %s, %s, %s, %s, %s) on conflict do nothing returning credential_id",
            (credential_id, user_id, rp_id, public_key, alg, sign_count, name))
        return "ok" if await cur.fetchone() else "exists"


async def passkey_used(credential_id: str, sign_count: int) -> bool:
    """Remember a sign-in with this passkey: its counter and the moment. ONE statement that also
    holds the counter rule, so of two requests bringing the same assertion one gets False."""
    row = await _one(
        "update passkeys set sign_count = %(n)s, last_used_at = now() where credential_id = %(id)s "
        "and (sign_count < %(n)s or (sign_count = 0 and %(n)s = 0)) returning credential_id",
        {"id": credential_id, "n": sign_count},
    )
    return row is not None


async def delete_passkey(user_id: UUID, credential_id: str) -> bool:
    """Remove a passkey of this user. False: the user has no such passkey."""
    if "\x00" in credential_id:  # as in passkey(): asked for by a path, which can carry %00
        return False
    row = await _one("delete from passkeys where credential_id = %s and user_id = %s returning credential_id",
                     (credential_id, user_id))
    return row is not None


async def delete_expired_codes() -> int:
    """Retention: one-time codes that expired more than a day ago."""
    async with pool.connection() as conn:
        cur = await conn.execute("delete from auth_codes where expires_at < now() - interval '1 day'")
        return cur.rowcount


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
    """The user's history: the sessions with at least one ask, newest first. The app opens a
    session at every launch; one that was opened and never used is not history."""
    return await _all(
        "select id, device_label, subject, started_at, ended_at, asks, questions, inside_deadline, "
        "p50_ttfa_ms, p50_overhead_ms, cost_usd from session_summary where user_id = %s and asks > 0 "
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
    await delete_photos([session_id])


async def delete_photos(session_ids: list[UUID]) -> None:
    for session_id in session_ids:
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
