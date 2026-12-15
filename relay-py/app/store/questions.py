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

    `practice_attempt` calls this to have something to grade against, `question_image` to learn the name of the photo.
    Both answer 404 when nothing comes back, so a question of somebody else looks like one that does not exist. The
    right answer is part of the row; the routes decide what of it leaves the relay.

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

    `practice_next` calls this first, takes the key errors out of the choices, and then asks `practice_stats` for the
    counts. The order rests on what `insert_attempt` has stored in `attempts`, so every answer changes what comes next.
    Nothing is reserved: two devices of one person that ask at the same moment can get the same question.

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

    `practice_attempt` calls this between `grade` and `practice_stats`, so the counts in its reply include this answer.
    The page repeats its request with the same id when no reply came, and even if both arrive at once, the primary key
    of `attempts`, which allows each id once, lets only one row in. The attempts go together with their question, after
    a purge, and with the account.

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

    `practice_next` and `practice_attempt` ask this last and hand the row to `_stats`, which works out the share of
    right answers. One statement reads all the counts, so they belong to the same moment. They are counted afresh from
    `attempts` and `questions` each time: nothing is kept between two requests.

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

    The route `questions` calls this for the History tab of the page. A question is in the list as soon as `finish_ask`
    has stored it, in this relay or in the Rust one. `search` finds the same question a little later, because it needs
    the embedding too.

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

    The route `search` calls this when `embed` has turned the words into a vector, the numbers that stand for their
    meaning. Postgres does the comparing, with the extension pgvector, which keeps an index on `questions.embedding`. A
    question from an ask that this relay has answered can be found moments later, one that the Rust relay has stored
    only after the next round of `embed_missing`.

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

    `run_ask` starts this in the background once `finish_ask` has stored the questions, because there must be rows to
    update. `backfill_embeddings` brings it the questions of the Rust relay and those of an earlier failure. The
    connection is borrowed from the pool (the set that all requests share) only when the model is done, not while it
    works. If both happen to work on one question at the same time, they write the same vector twice, and no harm is
    done.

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

    `embed_missing` in `app/main.py` calls this when the relay starts, and then again and again. It only picks the
    questions: `embed_questions` does the work and logs what goes wrong with it, while an error of the query here goes
    up to `embed_missing`, which logs it and tries again later. After a change of the embedding model, when all vectors
    were emptied by hand, the rounds fill them again one after the other.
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
