"""Stored questions: reading them, practising on them, and finding them by meaning."""

from __future__ import annotations

import logging
from uuid import UUID

from .. import config, embeddings
from . import db
from .db import _all, _one, _run

log = logging.getLogger("relay.store")

QUESTION_COLUMNS = (
    "q.id, q.idx as index, q.kind, q.lang, q.question_text, q.choices, q.answer, q.answer_text, "
    "q.accepted, q.explanation, q.confidence"
)


async def get_question(question_id: UUID, user_id: UUID) -> dict | None:
    """Read a question, its answer and the photos it was read from.

    Args:
        question_id (UUID): The question.
        user_id (UUID): Who asks for it. With PRACTICE_SCOPE=all, every question is theirs to read.

    Returns:
        dict | None: `QUESTION_COLUMNS` and the `images` of its ask. None: no such question for this user.
    """
    scope = "" if config.PRACTICE_SCOPE == "all" else "and q.user_id = %(user)s"
    return await _one(
        f"select {QUESTION_COLUMNS}, a.images from questions q join asks a on a.id = q.ask_id "
        f"where q.id = %(id)s {scope}",
        {"id": question_id, "user": user_id},
    )


async def next_question(user_id: UUID, lang: str, kind: str) -> dict | None:
    """Pick the question to practise: never practised first, then last answered wrong, then least practised.

    Equals are drawn at random. A question without text is never picked.

    Args:
        user_id (UUID): Who practises.
        lang (str): fr | en | other | any.
        kind (str): mcq | blank | any.

    Returns:
        dict | None: The question without its answer. Its `choices` still hold the key errors. None: none fits.
    """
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


async def insert_attempt(
    attempt_id: UUID | None,
    user_id: UUID,
    question_id: UUID,
    given: str,
    correct: bool,
    elapsed_ms: int | None,
    deadline_s: float | None,
) -> None:
    """Store one practice answer. One already stored under the same id stays as it is, whoever gave it.

    Args:
        attempt_id (UUID | None): The page's own id for it, None to make one here.
        user_id (UUID): Who answered.
        question_id (UUID): The question.
        given (str): The answer as it was given.
        correct (bool): How it was graded.
        elapsed_ms (int | None): How long the person took, None when not measured.
        deadline_s (float | None): The time limit they had chosen, None when none was sent.
    """
    await _run(
        "insert into attempts (id, user_id, question_id, given, correct, elapsed_ms, deadline_s) "
        "values (coalesce(%s, gen_random_uuid()), %s, %s, %s, %s, %s, %s) on conflict (id) do nothing",
        (attempt_id, user_id, question_id, given, correct, elapsed_ms, deadline_s),
    )


async def practice_stats(user_id: UUID) -> dict:
    """Count the user's attempts, and the questions within PRACTICE_SCOPE.

    Args:
        user_id (UUID): Who practises.

    Returns:
        dict: `attempts`, `correct` (of those) and `questions`, which counts the ones without text too, though
            next_question never picks them.
    """
    scope = "" if config.PRACTICE_SCOPE == "all" else "where user_id = %(user)s"
    return await _one(
        "select (select count(*) from attempts where user_id = %(user)s) as attempts, "
        "       (select count(*) from attempts where user_id = %(user)s and correct) as correct, "
        f"      (select count(*) from questions {scope}) as questions",
        {"user": user_id},
    )


async def recent_questions(user_id: UUID, limit: int = 100) -> list[dict]:
    """List the user's own questions, newest first, with their answers.

    Args:
        user_id (UUID): Whose questions.
        limit (int): The most to return.

    Returns:
        list[dict]: `QUESTION_COLUMNS` and `created_at`.
    """
    return await _all(
        f"select {QUESTION_COLUMNS}, q.created_at from questions q where q.user_id = %s "
        "order by q.created_at desc limit %s",
        (user_id, limit),
    )


async def search(user_id: UUID, vector: list[float], k: int) -> list[dict]:
    """Find the user's questions closest in meaning to a vector.

    Args:
        user_id (UUID): Whose questions.
        vector (list[float]): The words searched for, embedded.
        k (int): The most to return.

    Returns:
        list[dict]: Closest first, with `similarity` (1 is the same meaning). A question not yet embedded is missing.
    """
    literal = "[" + ",".join(f"{x:.6f}" for x in vector) + "]"
    return await _all(
        "select q.id, q.kind, q.lang, q.question_text, q.answer, q.answer_text, q.explanation, q.created_at, "
        "       1 - (q.embedding <=> %(v)s::vector) as similarity "
        "from questions q where q.user_id = %(user)s and q.embedding is not null "
        "order by q.embedding <=> %(v)s::vector limit %(k)s",
        {"v": literal, "user": user_id, "k": k},
    )


async def embed_questions(rows: list[tuple[UUID, str]]) -> None:
    """Fill questions.embedding. Best effort: failures leave NULL for the next backfill.

    Args:
        rows (list[tuple[UUID, str]]): The id and the text of each question. One without text is skipped.
    """
    rows = [(qid, text) for qid, text in rows if text.strip()]
    if not rows:
        return
    try:
        vectors = await embeddings.embed([text for _, text in rows])
        async with db.pool.connection() as conn:
            for (qid, _), vector in zip(rows, vectors):
                literal = "[" + ",".join(f"{x:.6f}" for x in vector) + "]"
                await conn.execute("update questions set embedding = %s::vector where id = %s", (literal, qid))
    except Exception:
        log.exception("embedding failed for %d question(s)", len(rows))


async def backfill_embeddings() -> None:
    """Embed the questions that have no embedding yet, newest first, 500 at most per call.

    They come from the Rust relay, which stores none, or from an attempt that failed. Runs every EMBED_EVERY_S.
    """
    # ponytail: scans questions for missing embeddings. Add a partial index (where embedding is
    # null) if the table grows past what a scan every EMBED_EVERY_S can afford.
    rows = await _all(
        "select id, question_text from questions where embedding is null and btrim(question_text) <> '' "
        "order by created_at desc limit 500"
    )
    if rows:
        log.info("backfilling %d embedding(s)", len(rows))
        await embed_questions([(r["id"], r["question_text"]) for r in rows])
