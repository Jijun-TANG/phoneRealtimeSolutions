"""The model's reply in the shapes of the API (BUILD_PLAN §6)."""

from __future__ import annotations

from uuid import uuid4


def build_questions(data: dict | None) -> tuple[list[dict], list[str]]:
    """Pair answers[i] with reviews[i] into the Question shape of the API.

    The answers decide how many questions there are. A review that is missing or incomplete leaves its texts
    empty, a `kind` that is not given is told by whether there are choices, a `lang` that is not given is
    `other`, and a confidence that is not a number is 0.5.

    `run_ask` calls this when the model call has ended: with the reply if it is complete, with None after a refusal, an
    error or a timeout. The questions then go to the phone in the `review` event, into the table `questions` through
    `finish_ask`, and to `embed_questions`, which makes them searchable. Their ids are made here, so the phone, the
    history and the practice page all know a question by the same one. A complete reply without any question makes
    `_outcome` call the ask failed. The Rust relay has a version of its own in `relay-rs/src/ask/questions.rs`.

    Args:
        data (dict | None): The model's parsed reply. None: there is none to read.

    Returns:
        tuple[list[dict], list[str]]: The questions, each with a new id, and the issues the model reported.

    Raises:
        TypeError: Something that must be a list is a number or true. Possible when no schema holds the model
            (LLM_STRUCTURED=prompt).
        KeyError: The same, for `reviews` sent as an object.
    """
    data = data or {}
    answers, reviews = data.get("answers") or [], data.get("reviews") or []
    questions = []
    for i, entry in enumerate(answers):
        review = reviews[i] if i < len(reviews) and isinstance(reviews[i], dict) else {}
        answer = str(entry.get("answer", "")).strip() if isinstance(entry, dict) else str(entry).strip()
        try:
            confidence = min(1.0, max(0.0, float(entry.get("confidence", 0.5))))
        except (AttributeError, TypeError, ValueError):
            confidence = 0.5
        choices = [
            {"label": str(c.get("label", "")), "text": str(c.get("text", "")), "key_error": str(c.get("key_error", ""))}
            for c in review.get("choices") or []
            if isinstance(c, dict)
        ]
        questions.append(
            {
                "id": str(uuid4()),
                "index": i + 1,
                "kind": review.get("kind")
                if review.get("kind") in ("mcq", "blank")
                else ("mcq" if choices else "blank"),
                "lang": review.get("lang") if review.get("lang") in ("fr", "en") else "other",
                "question_text": str(review.get("question_text", "")),
                "choices": choices,
                "answer": answer,
                "answer_text": str(review.get("answer_text", "")),
                "accepted": [str(a) for a in review.get("accepted") or []],
                "explanation": str(review.get("explanation", "")),
                "confidence": confidence,
            }
        )
    return questions, [str(x) for x in data.get("issues") or []]


def answer_event(answers: list, ttfa_ms: int, deadline_s: float) -> dict:
    """Build the data of the `answer` event.

    `run_ask` calls this the moment `stream_answer` has delivered the answers, and `Flight.emit` sends the result while
    the model still writes the reviews. If `scan_answers` has missed them, the call comes when the reply has ended, with
    what `parse_reply` has read. In the app `AskItem.apply` shows the answer from it, and the next question in line can
    go out. `replay` does not come here: it builds the same fields from the stored rows.

    Args:
        answers (list): The `answers` array as the model wrote it: objects, or bare answers.
        ttfa_ms (int): From the start of the handler to this answer.
        deadline_s (float): The time limit of the ask.

    Returns:
        dict: The answers, numbered from 1, the time they took, and whether that was too late. A confidence that
            is not a number is 0.5.
    """
    out = []
    for i, entry in enumerate(answers):
        entry = entry if isinstance(entry, dict) else {"answer": entry}
        try:
            confidence = min(1.0, max(0.0, float(entry.get("confidence", 0.5))))
        except (TypeError, ValueError):
            confidence = 0.5
        out.append({"index": i + 1, "answer": str(entry.get("answer", "")).strip(), "confidence": confidence})
    return {"answers": out, "ttfa_ms": ttfa_ms, "late": ttfa_ms > deadline_s * 1000}
