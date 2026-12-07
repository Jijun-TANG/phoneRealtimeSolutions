#!/usr/bin/env python3
"""
Screen Copilot relay
====================
Receives iPhone screen frames, decides *when* a frame is worth showing to a
vision LLM, and streams the answer back.

  WS   /ws        binary JPEG/PNG frames in  ->  JSON events out
                  text {"type":"ask","text":"..."} asks about the current screen
                  text {"type":"reset"} forgets recent comments
  POST /snapshot  one image in (raw body or multipart), plain-text answer out
                  (made for an iOS Shortcut bound to Back Tap / Action Button)
  GET  /health    "ok"

Any OpenAI-compatible chat-completions endpoint works: OpenRouter (Claude, GPT,
Gemini, Qwen...), OpenAI, Gemini's OpenAI endpoint, Ollama / LM Studio / vLLM.
Set MOCK_LLM=1 to exercise the whole pipeline without an API key.

Events sent on /ws (JSON text frames):
  {"type":"hello","model":...}
  {"type":"delta","text":...}            streamed tokens (never sent for SKIP)
  {"type":"answer","text":...,"mode":"watch|ask","latency_ms":...}
  {"type":"skip","latency_ms":...}       model had nothing useful to say
  {"type":"error","message":...}

Run:
  pip install -r requirements.txt
  export LLM_API_KEY=sk-or-...            # OpenRouter key (or any provider)
  export RELAY_TOKEN=$(openssl rand -hex 16)
  uvicorn server:app --host 0.0.0.0 --port 8000
"""
from __future__ import annotations

import asyncio
import base64
import hmac
import io
import json
import logging
import os
import time
from collections import Counter, deque
from typing import AsyncIterator

from fastapi import FastAPI, HTTPException, Request, WebSocket
from fastapi.responses import PlainTextResponse
from PIL import Image, ImageChops, ImageOps, ImageStat

# --------------------------------------------------------------------------- config


def _env(name: str, default, cast=str):
    raw = os.getenv(name)
    return default if raw in (None, "") else cast(raw)


LLM_BASE_URL = _env("LLM_BASE_URL", "https://openrouter.ai/api/v1")
LLM_API_KEY = _env("LLM_API_KEY", "")
LLM_MODEL = _env("LLM_MODEL", "anthropic/claude-haiku-5.5")
# Claude 5.5 models think adaptively by default and thinking tokens count toward
# max_tokens, so keep some headroom and ask for low effort (OpenRouter syntax).
# For OpenAI direct use {"reasoning_effort": "low"}; for Ollama use {}.
_DEFAULT_EXTRA = '{"reasoning": {"effort": "low", "exclude": true}}' if "openrouter.ai" in LLM_BASE_URL else "{}"
LLM_EXTRA_BODY: dict = json.loads(_env("LLM_EXTRA_BODY", _DEFAULT_EXTRA))
MAX_TOKENS = _env("MAX_TOKENS", 1024, int)
MAX_TOKENS_PARAM = _env("MAX_TOKENS_PARAM", "max_tokens")  # OpenAI direct: max_completion_tokens
LLM_TIMEOUT_S = _env("LLM_TIMEOUT_S", 30.0, float)
RELAY_TOKEN = _env("RELAY_TOKEN", "")
REPLY_LANGUAGE = _env("REPLY_LANGUAGE", "")  # e.g. "French"; empty = model decides

# Image handling. ~1280 px on the long edge keeps phone UI text legible and costs
# about 1k visual tokens on Claude (ceil(w/28) * ceil(h/28)).
MAX_SIDE = _env("MAX_SIDE", 1280, int)
JPEG_QUALITY = _env("JPEG_QUALITY", 72, int)
MAX_FRAME_BYTES = _env("MAX_FRAME_BYTES", 15 * 1024 * 1024, int)

# Gating (see README "Tuning the gate").
PIXEL_DELTA = _env("PIXEL_DELTA", 24, int)       # grey-level change that counts a thumb pixel as changed
MOTION_FRAC = _env("MOTION_FRAC", 0.003, float)  # vs previous frame -> "screen is moving"
NOVELTY_FRAC = _env("NOVELTY_FRAC", 0.01, float)  # vs last frame sent to the LLM -> "worth a look"
SETTLE_S = _env("SETTLE_S", 0.6, float)          # wait until the screen stops moving this long...
MAX_WAIT_S = _env("MAX_WAIT_S", 5.0, float)      # ...but never longer than this (video, games)
MIN_INTERVAL_S = _env("MIN_INTERVAL_S", 2.0, float)  # rate limit between LLM calls per phone
HISTORY = _env("HISTORY", 4, int)                # recent answers fed back to avoid repeats

MOCK_LLM = _env("MOCK_LLM", "0") == "1"
MOCK_DELAY_S = _env("MOCK_DELAY_S", 0.3, float)

SYSTEM_PROMPT = _env("SYSTEM_PROMPT", "") or (
    "You see the user's iPhone screen as a sequence of screenshots and act as a "
    "real-time copilot. Your replies are spoken aloud: plain text, no markdown, at "
    "most two short sentences. Be concrete about what is visible right now (an "
    "answer, a warning, the next step, a translation). Ignore the status bar."
)
if REPLY_LANGUAGE:
    SYSTEM_PROMPT += f" Always reply in {REPLY_LANGUAGE}."

WATCH_INSTRUCTION = (
    "This is the latest screen. If there is nothing genuinely useful to say, or you "
    "would repeat one of your recent comments, reply with exactly: SKIP"
)

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("relay")

# ---------------------------------------------------------------------- image utils

THUMB_SIZE = (96, 192)  # grey thumbnail used only for change detection
_DIFF_LUT = [255 if v > PIXEL_DELTA else 0 for v in range(256)]


def prepare(raw: bytes) -> tuple[bytes, Image.Image]:
    """Decode any image, downscale to MAX_SIDE, re-encode as JPEG.
    Also returns a small grey thumbnail for change detection."""
    with Image.open(io.BytesIO(raw)) as src:
        img = ImageOps.exif_transpose(src).convert("RGB")
    img.thumbnail((MAX_SIDE, MAX_SIDE), Image.Resampling.LANCZOS)
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=JPEG_QUALITY)
    thumb = img.convert("L").resize(THUMB_SIZE, Image.Resampling.BOX)
    return buf.getvalue(), thumb


def changed_fraction(a: Image.Image | None, b: Image.Image | None) -> float:
    """Share of thumbnail pixels whose grey level moved by more than PIXEL_DELTA."""
    if a is None or b is None:
        return 1.0
    diff = ImageChops.difference(a, b).point(_DIFF_LUT)
    return diff.histogram()[255] / (THUMB_SIZE[0] * THUMB_SIZE[1])


def is_skip(text: str) -> bool:
    return text.strip().strip(".!\"'` ").upper() == "SKIP"


def could_be_skip(text: str) -> bool:
    """True while a partial stream could still turn out to be 'SKIP'."""
    t = text.strip().upper()
    return len(t) <= 8 and ("SKIP".startswith(t) or t.startswith("SKIP"))


def build_prompt(mode: str, question: str | None, recent: list[str]) -> str:
    parts = []
    if recent:
        parts.append("Your recent comments (oldest first):\n" + "\n".join(f"- {r}" for r in recent))
    if mode == "ask":
        parts.append(f"The user asks: {question}")
    elif mode == "snapshot":
        parts.append("The user wants help with this screen. Give the single most useful observation or next step.")
    else:
        parts.append(WATCH_INSTRUCTION)
    return "\n\n".join(parts)


# ------------------------------------------------------------------------------ LLM

_client = None


def llm_client():
    global _client
    if _client is None:
        from openai import AsyncOpenAI  # imported lazily so MOCK_LLM needs no key

        headers = {"X-Title": "Screen Copilot"} if "openrouter.ai" in LLM_BASE_URL else None
        _client = AsyncOpenAI(
            base_url=LLM_BASE_URL,
            api_key=LLM_API_KEY or "not-needed",
            timeout=LLM_TIMEOUT_S,
            max_retries=1,
            default_headers=headers,
        )
    return _client


async def _mock_stream(jpeg: bytes, prompt: str) -> AsyncIterator[str]:
    await asyncio.sleep(MOCK_DELAY_S)
    with Image.open(io.BytesIO(jpeg)) as im:
        size, spread = im.size, ImageStat.Stat(im.convert("L")).stddev[0]
    if prompt.endswith("SKIP") and spread < 5:  # blank screen -> nothing to say
        yield "SKIP"
        return
    for word in f"Mock answer: a {size[0]}x{size[1]} screen with contrast {spread:.0f}.".split(" "):
        yield word + " "
        await asyncio.sleep(0.01)


async def llm_stream(jpeg: bytes, prompt: str) -> AsyncIterator[str]:
    """Stream text deltas for one screenshot + prompt."""
    if MOCK_LLM:
        async for delta in _mock_stream(jpeg, prompt):
            yield delta
        return
    image_url = "data:image/jpeg;base64," + base64.b64encode(jpeg).decode("ascii")
    kwargs = {
        "model": LLM_MODEL,
        "stream": True,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": prompt},
                    {"type": "image_url", "image_url": {"url": image_url}},
                ],
            },
        ],
        MAX_TOKENS_PARAM: MAX_TOKENS,
    }
    # No temperature on purpose: Claude 5.5 models reject non-default sampling params.
    if LLM_EXTRA_BODY:
        kwargs["extra_body"] = LLM_EXTRA_BODY
    stream = await llm_client().chat.completions.create(**kwargs)
    async for chunk in stream:
        if chunk.choices:
            text = getattr(chunk.choices[0].delta, "content", None)
            if text:
                yield text


# -------------------------------------------------------------------------- session


class Session:
    """One connected phone.

    ingest() runs for every frame and only updates state. A single worker task
    makes the LLM calls, so there is at most one call in flight per phone and it
    always uses the newest frame (latest-frame-wins; stale frames are dropped,
    never queued)."""

    def __init__(self, ws: WebSocket):
        self.ws = ws
        self.wake = asyncio.Event()
        self.send_lock = asyncio.Lock()
        self.closed = False
        self.latest: tuple[bytes, Image.Image] | None = None
        self.prev_thumb: Image.Image | None = None
        self.sent_thumb: Image.Image | None = None
        self.last_motion = 0.0
        self.motion_interval = 0.0  # EMA of frame spacing while the screen moves
        self.pending_since: float | None = None
        self.last_call = 0.0
        self.question: str | None = None
        self.recent: deque[str] = deque(maxlen=HISTORY)
        self.stats: Counter = Counter()

    async def send(self, event: dict) -> None:
        if self.closed:
            return
        try:
            async with self.send_lock:
                await self.ws.send_text(json.dumps(event, ensure_ascii=False))
        except Exception:
            self.closed = True

    async def ingest(self, raw: bytes) -> None:
        if len(raw) > MAX_FRAME_BYTES:
            raise ValueError(f"frame too large ({len(raw)} bytes)")
        jpeg, thumb = await asyncio.to_thread(prepare, raw)
        now = time.monotonic()
        self.stats["frames"] += 1
        if changed_fraction(thumb, self.prev_thumb) > MOTION_FRAC:
            dt = now - self.last_motion
            if 0 < dt < 3:
                self.motion_interval = dt if not self.motion_interval else 0.7 * self.motion_interval + 0.3 * dt
            self.last_motion = now
        self.prev_thumb = thumb
        self.latest = (jpeg, thumb)
        if changed_fraction(thumb, self.sent_thumb) > NOVELTY_FRAC:
            if self.pending_since is None:
                self.pending_since = now
        else:
            self.pending_since = None  # back to what the model already saw
        self.wake.set()

    def ask(self, question: str) -> None:
        self.question = question
        self.wake.set()

    def settle_s(self) -> float:
        # A slow sender (1 fps) needs a longer quiet period before "settled" means anything.
        return min(max(SETTLE_S, 1.3 * self.motion_interval), 3.0)

    async def worker(self) -> None:
        while not self.closed:
            await self.wake.wait()
            self.wake.clear()
            while self.latest and (self.question is not None or self.pending_since is not None):
                now = time.monotonic()
                if self.question is not None:
                    ready_at = now  # explicit question: answer right away
                else:
                    settled_at = self.last_motion + self.settle_s()
                    forced_at = self.pending_since + MAX_WAIT_S
                    ready_at = max(min(settled_at, forced_at), self.last_call + MIN_INTERVAL_S)
                if now < ready_at:
                    try:
                        await asyncio.wait_for(self.wake.wait(), timeout=ready_at - now)
                        self.wake.clear()
                    except asyncio.TimeoutError:
                        pass
                    continue  # re-evaluate with whatever arrived meanwhile
                jpeg, thumb = self.latest
                question, self.question = self.question, None
                self.sent_thumb, self.pending_since, self.last_call = thumb, None, time.monotonic()
                await self.respond(jpeg, "ask" if question else "watch", question)

    async def respond(self, jpeg: bytes, mode: str, question: str | None) -> None:
        self.stats["calls"] += 1
        prompt = build_prompt(mode, question, list(self.recent))
        parts: list[str] = []
        released = mode != "watch"  # in watch mode, hold tokens until it can't be SKIP
        t0 = time.monotonic()

        async def consume() -> None:
            nonlocal released
            async for delta in llm_stream(jpeg, prompt):
                parts.append(delta)
                if released:
                    await self.send({"type": "delta", "text": delta})
                elif not could_be_skip("".join(parts)):
                    released = True
                    await self.send({"type": "delta", "text": "".join(parts)})

        try:
            await asyncio.wait_for(consume(), timeout=LLM_TIMEOUT_S)
        except Exception as exc:  # network, provider error, timeout
            self.stats["errors"] += 1
            log.warning("LLM call failed: %r", exc)
            await self.send({"type": "error", "message": f"LLM call failed: {exc or type(exc).__name__}"[:300]})
            return
        text = "".join(parts).strip()
        ms = int((time.monotonic() - t0) * 1000)
        if mode == "watch" and (not text or is_skip(text)):
            self.stats["skips"] += 1
            await self.send({"type": "skip", "latency_ms": ms})
        else:
            text = text or "(no answer, try again)"
            self.recent.append(text)
            self.stats["answers"] += 1
            await self.send({"type": "answer", "text": text, "mode": mode, "latency_ms": ms})
        log.info("%s call %d ms | frames=%d calls=%d answers=%d skips=%d", mode, ms,
                 self.stats["frames"], self.stats["calls"], self.stats["answers"], self.stats["skips"])


# ------------------------------------------------------------------------------ app

app = FastAPI(title="Screen Copilot relay")


def _token_ok(token: str | None) -> bool:
    return not RELAY_TOKEN or hmac.compare_digest(token or "", RELAY_TOKEN)


def _bearer(header: str | None) -> str | None:
    if header and header.lower().startswith("bearer "):
        return header[7:].strip()
    return None


@app.get("/health", response_class=PlainTextResponse)
async def health() -> str:
    return "ok"


@app.websocket("/ws")
async def ws_endpoint(ws: WebSocket) -> None:
    token = ws.query_params.get("token") or _bearer(ws.headers.get("authorization"))
    if not _token_ok(token):
        await ws.close(code=1008)  # policy violation; rejected during the handshake
        return
    await ws.accept()
    session = Session(ws)
    worker = asyncio.create_task(session.worker())
    await session.send({"type": "hello", "model": "mock" if MOCK_LLM else LLM_MODEL})
    log.info("phone connected from %s", ws.client.host if ws.client else "?")
    try:
        while True:
            msg = await ws.receive()
            if msg["type"] == "websocket.disconnect":
                break
            if msg.get("bytes"):
                try:
                    await session.ingest(msg["bytes"])
                except Exception as exc:
                    await session.send({"type": "error", "message": f"bad frame: {exc}"[:300]})
            elif msg.get("text"):
                try:
                    data = json.loads(msg["text"])
                except ValueError:
                    continue
                if data.get("type") == "ask" and str(data.get("text", "")).strip():
                    session.ask(str(data["text"]).strip()[:2000])
                elif data.get("type") == "reset":
                    session.recent.clear()
    finally:
        session.closed = True
        session.wake.set()
        worker.cancel()
        log.info("phone disconnected | %s", dict(session.stats))


@app.post("/snapshot", response_class=PlainTextResponse)
async def snapshot(request: Request, q: str | None = None, token: str | None = None) -> str:
    """One screenshot in, spoken-style answer out. Body: raw image bytes or a
    multipart form with one file. Optional ?q=question."""
    if not _token_ok(token or _bearer(request.headers.get("authorization"))):
        raise HTTPException(status_code=401, detail="bad token")
    if request.headers.get("content-type", "").startswith("multipart/form-data"):
        form = await request.form()
        upload = next((v for v in form.values() if hasattr(v, "read")), None)
        raw = await upload.read() if upload else b""
    else:
        raw = await request.body()
    if not raw:
        raise HTTPException(status_code=400, detail="send the screenshot as the request body")
    if len(raw) > MAX_FRAME_BYTES:
        raise HTTPException(status_code=413, detail="image too large")
    try:
        jpeg, _ = await asyncio.to_thread(prepare, raw)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=f"not an image: {exc}") from exc
    mode = "ask" if q else "snapshot"

    async def collect() -> str:
        return "".join([d async for d in llm_stream(jpeg, build_prompt(mode, q, []))])

    try:
        text = await asyncio.wait_for(collect(), timeout=LLM_TIMEOUT_S)
    except Exception as exc:
        log.warning("snapshot LLM call failed: %r", exc)
        raise HTTPException(status_code=502, detail=f"LLM call failed: {exc or type(exc).__name__}"[:300]) from exc
    return text.strip() or "No answer."
