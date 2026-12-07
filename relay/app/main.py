"""AskRelay relay: routes, auth, and the ask stream. See docs/BUILD_PLAN.md §4.3 and §6."""
from __future__ import annotations

import asyncio
import hmac
import json
import logging
import re
import time
import unicodedata
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID, uuid4

from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

from . import config, llm, store

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("relay")
WEB = Path(__file__).parent / "web" / "index.html"

_tasks: set[asyncio.Task] = set()


def spawn(coro) -> asyncio.Task:
    """Run a coroutine in the background and keep a reference until it ends."""
    task = asyncio.create_task(coro)
    _tasks.add(task)
    task.add_done_callback(_tasks.discard)
    return task


async def embed_missing() -> None:
    """Questions stored by the Rust relay arrive without an embedding: this relay fills them in."""
    # ponytail: polls. Have the Rust relay tell this one (LISTEN/NOTIFY) if half a minute between
    # an ask and its search hit is ever too long.
    while True:
        try:
            await store.backfill_embeddings()
        except Exception:
            log.exception("embedding backfill failed")
        await asyncio.sleep(max(0.1, config.EMBED_EVERY_S))  # a 0 in .env must not become a busy loop


@asynccontextmanager
async def lifespan(_: FastAPI):
    config.check()
    await store.start()
    embedding = spawn(embed_missing())
    spawn(llm.warm(startup=True))
    log.info("relay %r ready: provider=%s profiles=%s", config.RELAY_NAME, config.PROVIDER,
             {d: str(p) for d, p in config.PROFILES.items()})
    yield
    embedding.cancel()
    await store.stop()


app = FastAPI(title="AskRelay relay", lifespan=lifespan)


class Arrival:
    """Stamp the moment a request's headers arrive, before the body is read or parsed.

    A handler only starts once the upload is parsed and the token checked, so a clock started
    there (overhead_ms) cannot see that part. pre_model_us starts here.
    """

    def __init__(self, inner) -> None:
        self.inner = inner

    async def __call__(self, scope, receive, send) -> None:
        if scope["type"] == "http":
            scope["askrelay.t_in"] = time.perf_counter()
        await self.inner(scope, receive, send)


app.add_middleware(Arrival)

# ----------------------------------------------------------------------------------- auth


@dataclass(frozen=True)
class User:
    id: UUID
    name: str


_user_cache: dict[UUID, tuple[float, dict | None]] = {}
USER_CACHE_S = 30.0


async def _user_row(user_id: UUID) -> dict | None:
    hit = _user_cache.get(user_id)
    if hit and time.monotonic() - hit[0] < USER_CACHE_S:
        return hit[1]
    row = await store.get_user(user_id)
    _user_cache[user_id] = (time.monotonic(), row)
    return row


async def current_user(authorization: str | None = Header(None)) -> User:
    """Verify the signed token. Fails closed: anything unexpected is a 401."""
    denied = HTTPException(status_code=401, detail="missing or invalid token")
    if not authorization or not authorization.lower().startswith("bearer "):
        raise denied
    uid_hex, _, signature = authorization[7:].strip().partition(".")
    try:
        user_id = UUID(hex=uid_hex)
    except ValueError:
        raise denied from None
    row = await _user_row(user_id)
    if row is None or row["revoked_at"] is not None:
        raise denied
    expected = config.make_token(user_id, row["token_version"]).partition(".")[2]
    if not hmac.compare_digest(signature, expected):
        raise denied
    return User(user_id, row["name"])


# -------------------------------------------------------------------------------- flights


class Flight:
    """One ask in flight: its SSE events so far, replayable to any request with the same key."""

    def __init__(self) -> None:
        self.events: list[tuple[str, dict]] = []
        self.done = False
        self.cond = asyncio.Condition()

    async def emit(self, name: str, data: dict) -> None:
        async with self.cond:
            self.events.append((name, data))
            self.cond.notify_all()

    async def finish(self) -> None:
        async with self.cond:
            self.done = True
            self.cond.notify_all()

    async def stream(self):
        sent = 0
        while True:
            async with self.cond:
                await self.cond.wait_for(lambda: sent < len(self.events) or self.done)
                batch, finished = self.events[sent:], self.done
            sent += len(batch)
            for name, data in batch:
                yield f"event: {name}\ndata: {json.dumps(data, ensure_ascii=False, default=str)}\n\n"
            if finished:
                return


INFLIGHT: dict[UUID, Flight] = {}
# ponytail: in-memory in-flight map, so one uvicorn worker only. Move to a pending-row lock
# (SELECT ... FOR UPDATE SKIP LOCKED) plus LISTEN/NOTIFY if the relay ever runs several workers.


def build_questions(data: dict | None) -> tuple[list[dict], list[str]]:
    """Pair answers[i] with reviews[i] into the Question shape of the API."""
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
            for c in review.get("choices") or [] if isinstance(c, dict)
        ]
        questions.append({
            "id": str(uuid4()),
            "index": i + 1,
            "kind": review.get("kind") if review.get("kind") in ("mcq", "blank") else ("mcq" if choices else "blank"),
            "lang": review.get("lang") if review.get("lang") in ("fr", "en") else "other",
            "question_text": str(review.get("question_text", "")),
            "choices": choices,
            "answer": answer,
            "answer_text": str(review.get("answer_text", "")),
            "accepted": [str(a) for a in review.get("accepted") or []],
            "explanation": str(review.get("explanation", "")),
            "confidence": confidence,
        })
    return questions, [str(x) for x in data.get("issues") or []]


def answer_event(answers: list, ttfa_ms: int, deadline_s: float) -> dict:
    out = []
    for i, entry in enumerate(answers):
        entry = entry if isinstance(entry, dict) else {"answer": entry}
        try:
            confidence = min(1.0, max(0.0, float(entry.get("confidence", 0.5))))
        except (TypeError, ValueError):
            confidence = 0.5
        out.append({"index": i + 1, "answer": str(entry.get("answer", "")).strip(), "confidence": confidence})
    return {"answers": out, "ttfa_ms": ttfa_ms, "late": ttfa_ms > deadline_s * 1000}


async def run_ask(flight: Flight, *, key: UUID, user: User, session_id: UUID, subject: str | None,
                  images: list[bytes], deadline_s: float, note: str | None, prep_ms: int | None, t0: float,
                  t_in: float | None = None) -> None:
    """The ask itself. Runs as its own task: a phone that disconnects doesn't cancel it."""

    def ms() -> int:
        return int((time.perf_counter() - t0) * 1000)

    ask_id, profile = uuid4(), config.profile_for(deadline_s)
    try:
        await flight.emit("accepted", {"ask_id": str(ask_id), "deadline_s": deadline_s, "model": profile.model})
        overhead_ms = ms()  # the handler's part of what the relay did before the model call
        pre_model_us = int((time.perf_counter() - (t0 if t_in is None else t_in)) * 1e6)  # all of it

        async def upload() -> list[dict]:
            try:
                return await store.put_images(session_id, ask_id, images)
            except Exception:
                log.exception("ask %s: photo not stored", ask_id)
                return []

        # Beside the model call, never before it: the pending row.
        inserted = spawn(store.insert_ask(ask_id, session_id, key, deadline_s, note, [], prep_ms, overhead_ms,
                                          profile.model, pre_model_us))
        # The photo waits for the answer. Uploaded beside the call, it competes with the asks that
        # arrive in the same burst: "beside" for this ask is "in front" for the next one.
        uploading: asyncio.Task | None = None
        answered = False

        async def watch_deadline() -> None:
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
                        uploading = spawn(upload())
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

        if final.status == "refused":
            status, issues = "refused", [final.error or "refused"]
        elif final.status != "ok":
            status, issues = "failed", [final.error or final.status]
        elif not questions:
            status, issues = "failed", issues or ["no legible question in the photo"]
        else:
            status = "late" if ttfa_ms > deadline_s * 1000 else "answered"
            await flight.emit("review", {"questions": questions, "issues": issues})

        try:
            await inserted
            stored = await (uploading or spawn(upload()))  # no early answer: the photo is still kept
            await store.finish_ask(
                client_id=key, session_id=session_id, user_id=user.id, status=status, issues=issues,
                ttfa_ms=ttfa_ms, total_ms=total_ms, model=final.model, questions=questions, images=stored,
                call={"provider": config.PROVIDER, "model": final.model, "effort": profile.effort,
                      "status": final.status, "ttfa_ms": llm_ttfa_ms, "latency_ms": latency_ms,
                      "input_tokens": final.input_tokens, "output_tokens": final.output_tokens,
                      "cost_usd": final.cost_usd, "error": final.error},
            )
            spawn(store.embed_questions([(UUID(q["id"]), q["question_text"]) for q in questions]))
        except Exception:
            log.exception("ask %s: result not stored", ask_id)
            issues = [*issues, "the relay could not store this result"]

        await flight.emit("done", {
            "ask_id": str(ask_id), "status": status, "deadline_s": deadline_s, "ttfa_ms": ttfa_ms,
            "total_ms": total_ms, "overhead_ms": overhead_ms, "model": final.model, "issues": issues,
        })
        log.info("ask user=%s ask=%s deadline=%gs model=%s status=%s ttfa_ms=%s total_ms=%s overhead_ms=%s",
                 user.name, ask_id, deadline_s, final.model, status, ttfa_ms, total_ms, overhead_ms)
    finally:
        await flight.finish()
        INFLIGHT.pop(key, None)


async def replay(flight: Flight, ask_id: UUID) -> None:
    """A finished ask, sent again as the same events. No model call."""
    results = await store.ask_results(ask_id=ask_id)
    ask = results[0]
    questions = ask.pop("questions")
    await flight.emit("accepted", {"ask_id": str(ask["ask_id"]), "deadline_s": ask["deadline_s"], "model": ask["model"]})
    if questions:
        await flight.emit("answer", {
            "answers": [{"index": q["index"], "answer": q["answer"], "confidence": q["confidence"]} for q in questions],
            "ttfa_ms": ask["ttfa_ms"], "late": ask["status"] == "late",
        })
        await flight.emit("review", {"questions": questions, "issues": ask["issues"]})
    await flight.emit("done", ask)


# --------------------------------------------------------------------------------- routes


@app.get("/healthz")
async def healthz() -> dict:
    return {"ok": True, "name": config.RELAY_NAME, "kind": "mac"}


@app.post("/v1/warm", status_code=204)
async def warm(_: User = Depends(current_user)) -> Response:
    spawn(llm.warm())
    return Response(status_code=204)


class SessionIn(BaseModel):
    device_label: str = Field(min_length=1, max_length=100)
    subject: str | None = Field(default=None, max_length=200)
    locale: str | None = Field(default=None, max_length=20)
    meta: dict = Field(default_factory=dict)


@app.post("/v1/sessions", status_code=201)
async def create_session(body: SessionIn, user: User = Depends(current_user)) -> dict:
    row = await store.create_session(user.id, body.device_label, body.subject, body.locale, body.meta)
    spawn(llm.warm())
    return {
        "session_id": row["id"],
        "provider": config.PROVIDER,
        "deadlines": [int(d) for d in config.DEADLINES],
        "default_deadline_s": config.DEFAULT_DEADLINE,
        "profiles": {str(d): str(p) for d, p in config.PROFILES.items()},
    }


@app.get("/v1/sessions")
async def list_sessions(user: User = Depends(current_user)) -> list[dict]:
    return await store.list_sessions(user.id)


@app.get("/v1/sessions/{session_id}")
async def get_session(session_id: UUID, user: User = Depends(current_user)) -> dict:
    session = await store.get_session(session_id, user.id)
    if session is None:
        raise HTTPException(status_code=404, detail="unknown session")
    return {"session": session, "asks": await store.ask_results(session_id=session_id)}


@app.post("/v1/sessions/{session_id}/end")
async def end_session(session_id: UUID, user: User = Depends(current_user)) -> dict:
    summary = await store.end_session(session_id, user.id)
    if summary is None:
        raise HTTPException(status_code=404, detail="unknown session")
    return summary


@app.post("/v1/sessions/{session_id}/asks")
async def create_ask(
    request: Request,
    session_id: UUID,
    images: list[UploadFile] = File(...),
    deadline_s: float | None = Form(None),
    note: str | None = Form(None),
    idempotency_key: UUID = Header(...),
    x_client_prep_ms: int | None = Header(None),
    user: User = Depends(current_user),
) -> StreamingResponse:
    t0 = time.perf_counter()
    deadline = config.DEFAULT_DEADLINE if deadline_s is None else deadline_s
    if deadline not in config.DEADLINES:
        raise HTTPException(status_code=422, detail=f"deadline_s must be one of {[int(d) for d in config.DEADLINES]}")
    if not 1 <= len(images) <= config.MAX_IMAGES:
        raise HTTPException(status_code=422, detail=f"send 1 to {config.MAX_IMAGES} images")
    blobs = [await upload.read() for upload in images]
    for blob in blobs:
        if len(blob) > config.MAX_IMAGE_BYTES:
            raise HTTPException(status_code=413, detail="image too large")
        if not blob.startswith(b"\xff\xd8\xff"):
            raise HTTPException(status_code=415, detail="images must be JPEG")

    key = idempotency_key
    flight = INFLIGHT.get(key)
    if flight is None:  # no await between the lookup and the insert: one flight per key
        flight = INFLIGHT[key] = Flight()
        try:
            session, existing = await store.precheck(session_id, user.id, key)
            if existing is not None and existing["user_id"] != str(user.id):
                raise HTTPException(status_code=409, detail="this Idempotency-Key belongs to another ask")
            if existing is not None and existing["status"] != "pending":
                await replay(flight, UUID(existing["id"]))
                await flight.finish()
                INFLIGHT.pop(key, None)
            elif session is None:
                raise HTTPException(status_code=404, detail="unknown session")
            elif session["ended_at"] is not None:
                raise HTTPException(status_code=409, detail="this session has ended")
            else:
                spawn(run_ask(flight, key=key, user=user, session_id=session_id, subject=session["subject"],
                              images=blobs, deadline_s=deadline, note=note, prep_ms=x_client_prep_ms, t0=t0,
                              t_in=request.scope.get("askrelay.t_in")))
        except BaseException as exc:  # release anyone who joined this flight, then re-raise
            detail = exc.detail if isinstance(exc, HTTPException) else "the relay could not start this ask"
            await flight.emit("done", {"status": "failed", "issues": [detail]})
            await flight.finish()
            INFLIGHT.pop(key, None)
            raise
    return StreamingResponse(
        flight.stream(), media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )


@app.get("/v1/search")
async def search(q: str = Query(min_length=1, max_length=500), k: int = Query(5, ge=1, le=50),
                 user: User = Depends(current_user)) -> list[dict]:
    vector = (await store.embed([q]))[0]
    return await store.search(user.id, vector, k)


@app.get("/v1/questions")
async def questions(user: User = Depends(current_user)) -> list[dict]:
    return await store.recent_questions(user.id)


@app.get("/v1/questions/{question_id}/image")
async def question_image(question_id: UUID, user: User = Depends(current_user)) -> Response:
    question = await store.get_question(question_id, user.id)
    if question is None or not question["images"]:
        raise HTTPException(status_code=404, detail="no photo for this question")
    return Response(await store.get_image(question["images"][0]["key"]), media_type="image/jpeg")


# ------------------------------------------------------------------------------- practice


def normalize(text: str) -> str:
    """Case, accents, punctuation and extra spaces don't count when checking an answer."""
    text = unicodedata.normalize("NFKD", text.casefold())
    text = "".join(ch for ch in text if not unicodedata.combining(ch))
    return " ".join(re.sub(r"[^\w\s]", " ", text).split())


def grade(question: dict, given: str) -> bool:
    # ponytail: naive normalised match. Upgrade to embedding similarity or an LLM grader
    # if correct answers get rejected.
    got = normalize(given)
    if not got:
        return False
    if question["kind"] == "mcq":
        return got == normalize(question["answer"])
    accepted = [question["answer"], question["answer_text"], *question["accepted"]]
    return got in {normalize(a) for a in accepted if a}


def _stats(row: dict) -> dict:
    attempts = row["attempts"]
    return {**row, "accuracy": round(row["correct"] / attempts, 3) if attempts else None}


@app.get("/v1/practice/next")
async def practice_next(lang: str = Query("any", pattern="^(fr|en|other|any)$"),
                        kind: str = Query("any", pattern="^(mcq|blank|any)$"),
                        user: User = Depends(current_user)) -> dict:
    question = await store.next_question(user.id, lang, kind)
    if question is not None:  # never send the answer or the key errors with the question
        question["choices"] = [{"label": c["label"], "text": c["text"]} for c in question["choices"]]
    return {"question": question, "stats": _stats(await store.practice_stats(user.id))}


class AttemptIn(BaseModel):
    question_id: UUID
    given: str = Field(max_length=500)
    elapsed_ms: int | None = Field(default=None, ge=0)
    deadline_s: float | None = Field(default=None, ge=0)


@app.post("/v1/practice/attempts")
async def practice_attempt(body: AttemptIn, user: User = Depends(current_user)) -> dict:
    question = await store.get_question(body.question_id, user.id)
    if question is None:
        raise HTTPException(status_code=404, detail="unknown question")
    correct = grade(question, body.given)
    await store.insert_attempt(user.id, body.question_id, body.given, correct, body.elapsed_ms, body.deadline_s)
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
        "stats": _stats(await store.practice_stats(user.id)),
    }


@app.get("/", include_in_schema=False)
async def index() -> FileResponse:
    return FileResponse(WEB, media_type="text/html")
