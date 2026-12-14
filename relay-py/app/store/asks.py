"""The ask path: the check before the model call, the pending row, the result, and reading it back."""

from __future__ import annotations

from uuid import UUID

from psycopg.types.json import Jsonb

from . import db
from .db import _all, _one, _run
from .questions import QUESTION_COLUMNS

_ASK_COLUMNS = (
    "a.id as ask_id, a.status, a.deadline_s, a.ttfa_ms, a.total_ms, a.overhead_ms, a.model, a.issues, a.created_at"
)


async def precheck(session_id: UUID, user_id: UUID, client_id: UUID) -> tuple[dict | None, dict | None]:
    """Read the session, and any ask already stored under this key: one round trip before the model call.

    The ask is looked up by its key alone, so it may be another user's: the caller compares its `user_id`.

    Args:
        session_id (UUID): The session in the request's path.
        user_id (UUID): Who asks.
        client_id (UUID): The Idempotency-Key.

    Returns:
        tuple[dict | None, dict | None]: The session (`id`, `subject`, `ended_at`), None when this user has no such
            one, then the ask (`id`, `settled`, `user_id`), None when the key is new. They come as JSON: ids are text.
            An ask that is pending or failed is not settled: the next request with its key runs it again.
    """
    row = await _one(
        "select (select row_to_json(s) from (select id, subject, ended_at from sessions "
        "         where id = %s and user_id = %s) s) as session, "
        "       (select row_to_json(a) from (select a.id, a.status in ('answered', 'late', 'refused') as settled, "
        "         s.user_id from asks a join sessions s on s.id = a.session_id where a.client_id = %s) a) as ask",
        (session_id, user_id, client_id),
    )
    return row["session"], row["ask"]


async def insert_ask(
    ask_id: UUID,
    session_id: UUID,
    client_id: UUID,
    deadline_s: float,
    note: str | None,
    images: list[dict],
    client_prep_ms: int | None,
    overhead_ms: int,
    model: str,
    pre_model_us: int | None = None,
) -> None:
    """Write the pending row of an ask. The next run of an ask that is not settled takes over the row of its key.

    The row keeps its id, its llm_calls and nothing else: the rest is the new request's, or empty again. `excluded`
    is the row that would have been inserted, the defaults of the columns not named here included.

    Args:
        ask_id (UUID): The id of a new row, or the one the row has.
        session_id (UUID): The session of the ask.
        client_id (UUID): The Idempotency-Key.
        deadline_s (float): The time limit the person chose.
        note (str | None): What they typed beside the photo.
        images (list[dict]): What is stored of the photos, empty as long as they are not: finish_ask adds them.
        client_prep_ms (int | None): From the tap to the request, measured by the phone. None: it did not say.
        overhead_ms (int): From the handler's start to the model call.
        model (str): The model that is asked. finish_ask puts the one that answered.
        pre_model_us (int | None): From the request's headers to the model call, in microseconds. None: not measured.
    """
    await _run(
        "insert into asks (id, session_id, client_id, deadline_s, note, images, client_prep_ms, overhead_ms, "
        "  model, pre_model_us) "
        "values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s) "
        "on conflict (client_id) do update set session_id = excluded.session_id, deadline_s = excluded.deadline_s, "
        "  note = excluded.note, images = excluded.images, status = excluded.status, issues = excluded.issues, "
        "  client_prep_ms = excluded.client_prep_ms, overhead_ms = excluded.overhead_ms, ttfa_ms = excluded.ttfa_ms, "
        "  total_ms = excluded.total_ms, model = excluded.model, created_at = excluded.created_at, "
        "  answered_at = excluded.answered_at, pre_model_us = excluded.pre_model_us",
        (
            ask_id,
            session_id,
            client_id,
            deadline_s,
            note,
            Jsonb(images),
            client_prep_ms,
            overhead_ms,
            model,
            pre_model_us,
        ),
    )


async def finish_ask(
    *,
    client_id: UUID,
    session_id: UUID,
    user_id: UUID,
    status: str,
    issues: list[str],
    ttfa_ms: int | None,
    total_ms: int,
    model: str,
    call: dict,
    questions: list[dict],
    images: list[dict],
) -> UUID:
    """Store how an ask ended.

    One transaction: the llm_calls row (always), the questions, the photos and the ask's final state.

    Args:
        client_id (UUID): The Idempotency-Key, by which the row is found.
        session_id (UUID): The session of the ask.
        user_id (UUID): Who asked.
        status (str): answered | late | refused | failed.
        issues (list[str]): What to tell the person about the result.
        ttfa_ms (int | None): From the handler's start to the answer. None: there was none.
        total_ms (int): From the handler's start to the end of the model's reply.
        model (str): The model that answered, or the one that was asked when none did.
        call (dict): The llm_calls row by column name, without the ask's id.
        questions (list[dict]): The Question shape of the API, ids included.
        images (list[dict]): What photos.put_images returned, empty when the photos could not be stored.

    Returns:
        UUID: The id of the stored row.

    Raises:
        TypeError: No row has this key any more: its session was deleted while the model answered.
    """
    async with db.pool.connection() as conn, conn.transaction():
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
            (
                ask_id,
                call["provider"],
                call["model"],
                call["effort"],
                call["status"],
                call["ttfa_ms"],
                call["latency_ms"],
                call["input_tokens"],
                call["output_tokens"],
                call["cost_usd"],
                call["error"],
            ),
        )
        for q in questions:
            await conn.execute(
                "insert into questions (id, ask_id, session_id, user_id, idx, kind, lang, question_text, choices, "
                "answer, answer_text, accepted, explanation, confidence) "
                "values (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
                (
                    q["id"],
                    ask_id,
                    session_id,
                    user_id,
                    q["index"],
                    q["kind"],
                    q["lang"],
                    q["question_text"],
                    Jsonb(q["choices"]),
                    q["answer"],
                    q["answer_text"],
                    Jsonb(q["accepted"]),
                    q["explanation"],
                    q["confidence"],
                ),
            )
        return ask_id


async def ask_photos(ask_id: UUID) -> dict | None:
    """Read which photos of an ask are stored, for a replay that may bring the missing ones.

    Args:
        ask_id (UUID): The ask.

    Returns:
        dict | None: `session_id`, which names the photos in the bucket, and `images`, what is stored of them. None:
            the ask is no longer there.
    """
    return await _one("select session_id, images from asks where id = %s", (ask_id,))


async def add_photos(ask_id: UUID, images: list[dict]) -> None:
    """Record the photos that a replay stored. The row never ends with fewer than it had.

    Args:
        ask_id (UUID): The ask.
        images (list[dict]): What photos.put_images returned, the pages stored earlier included.
    """
    await _run(
        "update asks set images = %(images)s "
        "where id = %(id)s and jsonb_array_length(images) < jsonb_array_length(%(images)s)",
        {"images": Jsonb(images), "id": ask_id},
    )


async def ask_results(*, session_id: UUID | None = None, ask_id: UUID | None = None) -> list[dict]:
    """Read stored asks with their questions, oldest first (the AskResult shape of the API).

    Whose they are is not looked at here: the caller has checked it.

    Args:
        session_id (UUID | None): All asks of this session.
        ask_id (UUID | None): Or this one ask.

    Returns:
        list[dict]: The asks, each with its `questions` in the order they were read.
    """
    where, param = ("a.session_id = %s", session_id) if session_id else ("a.id = %s", ask_id)
    asks = await _all(f"select {_ASK_COLUMNS} from asks a where {where} order by a.created_at", (param,))
    if not asks:
        return []
    rows = await _all(
        f"select q.ask_id, {QUESTION_COLUMNS} from questions q where q.ask_id = any(%s) order by q.idx",
        ([a["ask_id"] for a in asks],),
    )
    by_ask: dict[UUID, list[dict]] = {}
    for row in rows:
        by_ask.setdefault(row.pop("ask_id"), []).append(row)
    for ask in asks:
        ask["questions"] = by_ask.get(ask["ask_id"], [])
    return asks
