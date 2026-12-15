"""Practice: the next question, and the answer someone gave to it."""

from __future__ import annotations

from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field

from .. import store
from ..grading import grade, normalize
from ..users import User, current_user

router = APIRouter()


def _stats(row: dict) -> dict:
    """Add the accuracy to the practice counts.

    `practice_next` and `practice_attempt` both end with this: `practice_stats` has read the counts, and the result goes
    into the reply as `stats`. On the page `showStats` writes it beside the Start button, as a number of answers and a
    percentage, and writes nothing before the first answer.

    Args:
        row (dict): From store.questions.practice_stats(): `attempts`, `correct`, `questions`.

    Returns:
        dict: The row and `accuracy`, from 0 to 1. None before the first attempt.
    """
    attempts = row["attempts"]
    return {**row, "accuracy": round(row["correct"] / attempts, 3) if attempts else None}


@router.get("/v1/practice/next")
async def practice_next(
    lang: str = Query("any", pattern="^(fr|en|other|any)$"),
    kind: str = Query("any", pattern="^(mcq|blank|any)$"),
    user: User = Depends(current_user),
) -> dict:
    """Pick the next question to practise.

    The page calls this when Start or Next is pressed (`nextQuestion`). `connect` on the page calls it too, to find out
    whether a token still works. The request comes in at the Rust relay and is passed on by its `proxy`; `current_user`
    checks the token here. Then `next_question` picks, the route takes the key errors out of the choices, and
    `practice_stats` counts. A question that was only shown leaves no trace: it counts when `practice_attempt` gets an
    answer to it.

    Args:
        lang (str): fr | en | other, or any.
        kind (str): mcq | blank, or any.
        user (User): The caller.

    Returns:
        dict: `question` without its answer, None when nothing matches, and `stats`.
    """
    question = await store.questions.next_question(user.id, lang, kind)
    if question is not None:  # never send the answer or the key errors with the question
        question["choices"] = [{"label": c["label"], "text": c["text"]} for c in question["choices"]]
    return {"question": question, "stats": _stats(await store.questions.practice_stats(user.id))}


class AttemptIn(BaseModel):
    """One answer given in practice, with the time it took and the limit it had.

    `attempt_id` is the page's own name for it: sent again after a lost reply, the answer counts once.
    """

    attempt_id: UUID | None = None
    question_id: UUID
    given: str = Field(max_length=500)
    elapsed_ms: int | None = Field(default=None, ge=0)
    deadline_s: float | None = Field(default=None, ge=0)


@router.post("/v1/practice/attempts")
async def practice_attempt(body: AttemptIn, user: User = Depends(current_user)) -> dict:
    """Grade a practice answer, store the attempt, and say what the right answer was.

    The page sends this when a choice is clicked, a word is entered, or its clock has run out (`submit`). One step
    follows the other: `get_question` reads the question with its answer, `grade` decides, `insert_attempt` stores, and
    only then does `practice_stats` count, so the new answer is included. When no reply comes, the page sends the same
    request again by itself (`insist`), and the answer is still stored only once. What is stored here decides what
    `next_question` picks later.

    Args:
        body (AttemptIn): The question and what was answered.
        user (User): The caller.

    Returns:
        dict: `correct`, the answer with its explanation, `key_error` (empty except after a wrong choice), and the
            new `stats`.

    Raises:
        HTTPException: 404 for a question this user cannot practise.
    """
    question = await store.questions.get_question(body.question_id, user.id)
    if question is None:
        raise HTTPException(status_code=404, detail="unknown question")
    correct = grade(question, body.given)
    await store.questions.insert_attempt(
        body.attempt_id, user.id, body.question_id, body.given, correct, body.elapsed_ms, body.deadline_s
    )
    key_error = ""
    if not correct and question["kind"] == "mcq":  # on a wrong choice: just the phrase naming the key error
        chosen = normalize(body.given)
        key_error = next((c["key_error"] for c in question["choices"] if normalize(c["label"]) == chosen), "")
    return {
        "correct": correct,
        "answer": question["answer"],
        "answer_text": question["answer_text"],
        "explanation": question["explanation"],
        "key_error": key_error,
        "stats": _stats(await store.questions.practice_stats(user.id)),
    }
