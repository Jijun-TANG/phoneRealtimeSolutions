"""One ask from its first event to its last: the model call, and what is stored beside and after it."""

from __future__ import annotations

import asyncio
import logging
import time
from uuid import UUID

from .. import config, llm, photos, store
from ..background import spawn
from ..config import Profile
from ..users import User
from . import flights
from .questions import answer_event, build_questions

log = logging.getLogger("relay")


def _outcome(
    final: llm.Final, questions: list[dict], issues: list[str], ttfa_ms: int | None, deadline_s: float
) -> tuple[str, list[str]]:
    """Say how an ask ended.

    The end of the call decides: after a timeout or an error in the reviews the ask is `failed`, even when its
    answer went out in time.

    Args:
        final (llm.Final): The model's reply.
        questions (list[dict]): What was read in it.
        issues (list[str]): What the model itself reported about the photo.
        ttfa_ms (int | None): From the start of the handler to the answer. Never None when there are questions.
        deadline_s (float): The time limit of the ask.

    Returns:
        tuple[str, list[str]]: The status (answered | late | failed | refused) and the issues to show.
    """
    if final.status == "refused":
        return "refused", [final.error or "refused"]
    if final.status != "ok":
        return "failed", [final.error or final.status]
    if not questions:
        return "failed", issues or ["no legible question in the photo"]
    return "late" if ttfa_ms > deadline_s * 1000 else "answered", issues


def _call_row(profile: Profile, final: llm.Final, ttfa_ms: int | None, latency_ms: int) -> dict:
    """Build the llm_calls row of one model call.

    Args:
        profile (Profile): What was asked for: the model and its effort.
        final (llm.Final): What came back.
        ttfa_ms (int | None): From the start of the call to its answers. None: it gave none.
        latency_ms (int): From the start of the call to its end.

    Returns:
        dict: The columns by name, without the ask's id.
    """
    return {
        "provider": config.PROVIDER,
        "model": final.model,
        "effort": profile.effort,
        "status": final.status,
        "ttfa_ms": ttfa_ms,
        "latency_ms": latency_ms,
        "input_tokens": final.input_tokens,
        "output_tokens": final.output_tokens,
        "cost_usd": final.cost_usd,
        "error": final.error,
    }


async def run_ask(
    flight: flights.Flight,
    *,
    key: UUID,
    ask_id: UUID,
    user: User,
    session_id: UUID,
    subject: str | None,
    images: list[bytes],
    deadline_s: float,
    note: str | None,
    prep_ms: int | None,
    t0: float,
    t_in: float | None = None,
) -> None:
    """Answer one ask: call the model, send its events, store the result.

    Runs as its own task: a phone that disconnects doesn't cancel it.

    Args:
        flight (flights.Flight): Where the events go. Always finished at the end, and no longer in INFLIGHT.
        key (UUID): The Idempotency-Key of the ask.
        ask_id (UUID): A new one, or that of the stored ask that is run again.
        user (User): Who asks.
        session_id (UUID): The session of the ask.
        subject (str | None): The session's subject, a hint for the model.
        images (list[bytes]): The JPEGs, first page first.
        deadline_s (float): The time limit. A late answer and the review get config.GRACE seconds more, then the
            call is cut.
        note (str | None): What the user adds for the model.
        prep_ms (int | None): What the phone spent before it sent the ask. Stored, nothing else.
        t0 (float): time.perf_counter() at the start of the handler: the deadline runs from here.
        t_in (float | None): The same clock when the headers arrived. None: not stamped, t0 stands in.
    """

    def ms() -> int:
        """Read the clock of this ask.

        Returns:
            int: Milliseconds since the handler started.
        """
        return int((time.perf_counter() - t0) * 1000)

    profile = config.profile_for(deadline_s)
    try:
        await flight.emit("accepted", {"ask_id": str(ask_id), "deadline_s": deadline_s, "model": profile.model})
        overhead_ms = ms()  # the handler's part of what the relay did before the model call
        pre_model_us = int((time.perf_counter() - (t0 if t_in is None else t_in)) * 1e6)  # all of it

        # Beside the model call, never before it: the pending row.
        inserted = spawn(
            store.asks.insert_ask(
                ask_id, session_id, key, deadline_s, note, [], prep_ms, overhead_ms, profile.model, pre_model_us
            )
        )
        # The photo waits for the answer. Uploaded beside the call, it competes with the asks that
        # arrive in the same burst: "beside" for this ask is "in front" for the next one.
        uploading: asyncio.Task | None = None
        answered = False

        async def watch_deadline() -> None:
            """Send `timeout` when the deadline passes without an answer. The model call goes on."""
            await asyncio.sleep(max(0.0, deadline_s - (time.perf_counter() - t0)))
            if not answered:
                await flight.emit("timeout", {"deadline_s": deadline_s})

        watcher = spawn(watch_deadline())
        ttfa_ms = llm_ttfa_ms = None
        final: llm.Final | None = None
        t_llm = time.perf_counter()
        try:
            async with asyncio.timeout(max(0.1, deadline_s + config.GRACE - (time.perf_counter() - t0))):
                async for kind, value in llm.stream_answer(images, profile, note, subject):
                    if kind == "answers" and not answered and value:
                        answered, ttfa_ms = True, ms()
                        llm_ttfa_ms = int((time.perf_counter() - t_llm) * 1000)
                        await flight.emit("answer", answer_event(value, ttfa_ms, deadline_s))
                        uploading = spawn(photos.put_images(session_id, ask_id, images))
                    elif kind == "final":
                        final = value
        except TimeoutError:
            final = llm.Final("timeout", profile.model, error=f"no reply within {deadline_s + config.GRACE:g} s")
        except Exception as exc:  # a bug or an unexpected provider failure must still end the stream
            log.exception("ask %s: model call failed", ask_id)
            final = llm.Final("error", profile.model, error=f"{type(exc).__name__}: {exc}"[:300])
        finally:
            watcher.cancel()
        if final is None:
            final = llm.Final("error", profile.model, error="the model stream ended without a result")
        total_ms = ms()
        latency_ms = int((time.perf_counter() - t_llm) * 1000)

        questions, issues = build_questions(final.data if final.status == "ok" else None)
        if final.status == "ok" and questions and not answered:  # the scanner missed it: answer now
            answered, ttfa_ms, llm_ttfa_ms = True, total_ms, latency_ms
            await flight.emit("answer", answer_event(final.data["answers"], ttfa_ms, deadline_s))

        status, issues = _outcome(final, questions, issues, ttfa_ms, deadline_s)
        if status in ("answered", "late"):
            await flight.emit("review", {"questions": questions, "issues": issues})

        # No early answer: the photo is still kept.
        stored = await (uploading or photos.put_images(session_id, ask_id, images))
        try:
            await inserted
            await store.asks.finish_ask(
                client_id=key,
                session_id=session_id,
                user_id=user.id,
                status=status,
                issues=issues,
                ttfa_ms=ttfa_ms,
                total_ms=total_ms,
                model=final.model,
                questions=questions,
                images=stored,
                call=_call_row(profile, final, llm_ttfa_ms, latency_ms),
            )
            spawn(store.questions.embed_questions([(UUID(q["id"]), q["question_text"]) for q in questions]))
        except Exception:
            log.exception("ask %s: result not stored", ask_id)
            issues = [*issues, "the relay could not store this result"]

        # The key first, then `done`: a phone may send its next request the instant it reads that. What the row says
        # now decides about it (store.asks.precheck).
        flights.leave(key, flight)
        await flight.emit(
            "done",
            {
                "ask_id": str(ask_id),
                "status": status,
                "deadline_s": deadline_s,
                "ttfa_ms": ttfa_ms,
                "total_ms": total_ms,
                "overhead_ms": overhead_ms,
                "model": final.model,
                "issues": issues,
                "photos_stored": len(stored) == len(images),
            },
        )
        log.info(
            "ask user=%s ask=%s deadline=%gs model=%s status=%s ttfa_ms=%s total_ms=%s overhead_ms=%s",
            user.name,
            ask_id,
            deadline_s,
            final.model,
            status,
            ttfa_ms,
            total_ms,
            overhead_ms,
        )
    finally:
        await flight.finish()
        flights.leave(key, flight)


async def replay(flight: flights.Flight, *, key: UUID, ask_id: UUID, images: list[bytes]) -> None:
    """Send a finished ask again, from storage, as the same events. No model call.

    Photos that are missing in the photo store are stored now, from this request, which carries them again: once the
    answer and the review are out, and before `done`. A `timeout` is not stored, so not sent again. Runs as its own
    task, like run_ask().

    Args:
        flight (flights.Flight): Where the events go. Always finished at the end, and no longer in INFLIGHT.
        key (UUID): The Idempotency-Key of the ask.
        ask_id (UUID): The stored ask.
        images (list[bytes]): The photos of this request, first page first.
    """
    done = {"status": "failed", "issues": ["the stored result could not be read"], "photos_stored": False}
    try:
        (ask,) = await store.asks.ask_results(ask_id=ask_id)
        questions = ask.pop("questions")
        await flight.emit(
            "accepted", {"ask_id": str(ask["ask_id"]), "deadline_s": ask["deadline_s"], "model": ask["model"]}
        )
        if questions:
            await flight.emit(
                "answer",
                {
                    "answers": [
                        {"index": q["index"], "answer": q["answer"], "confidence": q["confidence"]} for q in questions
                    ],
                    "ttfa_ms": ask["ttfa_ms"],
                    "late": ask["status"] == "late",
                },
            )
            await flight.emit("review", {"questions": questions, "issues": ask["issues"]})
        done = {**ask, "photos_stored": await _store_missing_photos(ask_id, images)}
    except Exception:
        log.exception("ask %s: not replayed", ask_id)
    finally:
        flights.leave(key, flight)
        await flight.emit("done", done)
        await flight.finish()


async def _store_missing_photos(ask_id: UUID, images: list[bytes]) -> bool:
    """Store the photos of a finished ask that its row does not have, under the names they would have had.

    Args:
        ask_id (UUID): The ask.
        images (list[bytes]): All its photos, first page first.

    Returns:
        bool: Every photo is stored now, and the row says so. Never raises.
    """
    try:
        row = await store.asks.ask_photos(ask_id)
        stored = row["images"]
        if len(stored) < len(images):
            stored = await photos.put_images(row["session_id"], ask_id, images, stored)
            await store.asks.add_photos(ask_id, stored)
        return len(stored) >= len(images)
    except Exception:
        log.exception("ask %s: photos not recorded", ask_id)
        return False
