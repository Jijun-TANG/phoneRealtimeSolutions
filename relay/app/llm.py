"""LLM layer: prompt, schema, the answers-first scanner, and the backends.

stream_answer() yields ("answers", list) once, as soon as the model has finished the
"answers" array, then ("final", Final) with the parsed reply, usage and status.
"""
from __future__ import annotations

import asyncio
import base64
import json
import logging
import time
from dataclasses import dataclass
from typing import AsyncIterator

from . import config
from .config import Profile

log = logging.getLogger("relay.llm")

SYSTEM_PROMPT = (config.ROOT / "shared" / "system_prompt.txt").read_text(encoding="utf-8").strip()
ANSWER_SCHEMA: dict = json.loads((config.ROOT / "shared" / "answer_schema.json").read_text(encoding="utf-8"))
MAX_TOKENS = 16000  # a backstop: thinking counts toward it, so never lowball

# USD per million tokens (input, output). Used for llm_calls.cost_usd.
PRICES = {
    "claude-opus-5-5": (4.0, 20.0),
    "claude-sonnet-5-5": (2.0, 10.0),
    "claude-haiku-5-5": (0.10, 0.50),
    "claude-fable-5-2": (8.0, 40.0),
    "claude-opus-5": (5.0, 25.0),
    "claude-opus-4-8": (5.0, 25.0),
}


@dataclass
class Final:
    status: str  # ok | refused | error | timeout
    model: str
    data: dict | None = None  # {"answers": [...], "reviews": [...], "issues": [...]}
    input_tokens: int | None = None
    output_tokens: int | None = None
    cost_usd: float | None = None
    error: str | None = None


# ----------------------------------------------------------------------- pure helpers


def scan_answers(buf: str) -> list | None:
    """Return the "answers" array as soon as it is complete in a partial JSON reply."""
    # ponytail: rescans the buffer on every delta. Fine: the array closes within a few dozen tokens.
    key = buf.find('"answers"')
    start = buf.find("[", key) if key >= 0 else -1
    if start < 0:
        return None
    depth, in_string, escaped = 0, False, False
    for pos in range(start, len(buf)):
        ch = buf[pos]
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch in "[{":
            depth += 1
        elif ch in "]}":
            depth -= 1
            if depth == 0:
                try:
                    value = json.loads(buf[start : pos + 1])
                except ValueError:
                    return None
                return value if isinstance(value, list) else None
    return None


def parse_reply(text: str) -> dict:
    """Parse the model's JSON reply. Tolerates code fences or prose around the object."""
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        raise ValueError("no JSON object in the reply")
    data = json.loads(text[start : end + 1])
    if not isinstance(data, dict):
        raise ValueError("the reply is not a JSON object")
    return data


def system_prompt(subject: str | None, in_prompt_schema: bool) -> str:
    parts = [SYSTEM_PROMPT]
    if config.REPLY_LANGUAGE:
        parts.append(f"Answer in {config.REPLY_LANGUAGE}.")
    if subject:
        parts.append(f"Subject: {subject}.")
    if in_prompt_schema:
        parts.append("The JSON must match this schema exactly:\n" + json.dumps(ANSWER_SCHEMA))
    return "\n".join(parts)


def supports_fallbacks(model: str) -> bool:
    """Server-side refusal fallbacks exist on these Claude models. Haiku 5.5 has none."""
    return model.startswith(("claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"))


def cost_usd(profile: Profile, model: str, tokens_in: int | None, tokens_out: int | None) -> float | None:
    price = PRICES.get(model)
    if price is None or tokens_in is None or tokens_out is None:
        return None
    factor = 2.0 if profile.fast else 1.0  # fast mode is billed at twice the standard rate
    return round(factor * (tokens_in * price[0] + tokens_out * price[1]) / 1e6, 6)


# --------------------------------------------------------------------------- anthropic

_anthropic_client = None


def anthropic_client():
    global _anthropic_client
    if _anthropic_client is None:
        import anthropic
        import httpx2

        # The HTTP client drops idle connections after 5 s by default. Keeping them for 120 s
        # means an ask rarely pays a TLS handshake (POST /v1/warm refreshes them).
        http = anthropic.DefaultAsyncHttpxClient(
            limits=httpx2.Limits(max_connections=50, max_keepalive_connections=20, keepalive_expiry=120)
        )
        _anthropic_client = anthropic.AsyncAnthropic(
            max_retries=1,
            timeout=anthropic.Timeout(max(config.DEADLINES) + config.GRACE, connect=5.0),
            http_client=http,
        )
    return _anthropic_client


def anthropic_request(images: list[bytes], profile: Profile, note: str | None, subject: str | None) -> dict:
    """Keyword arguments for client.beta.messages.stream(). Pure, so tests can check the shape."""
    content: list[dict] = []
    for page, jpeg in enumerate(images, 1):
        if len(images) > 1:
            content.append({"type": "text", "text": f"Page {page}"})
        content.append(
            {
                "type": "image",
                "source": {"type": "base64", "media_type": "image/jpeg", "data": base64.b64encode(jpeg).decode("ascii")},
            }
        )
    content.append({"type": "text", "text": note or "Answer the question(s) in the photo."})

    schema_mode = config.STRUCTURED == "schema"
    # No temperature/top_p/top_k, no prefill, no budget_tokens: current models reject them.
    output_config: dict = {"effort": "low" if profile.effort in (None, "off") else profile.effort}
    if schema_mode:
        output_config["format"] = {"type": "json_schema", "schema": ANSWER_SCHEMA}
    kwargs: dict = {
        "model": profile.model,
        "max_tokens": MAX_TOKENS,
        "system": system_prompt(subject, in_prompt_schema=not schema_mode),
        "messages": [{"role": "user", "content": content}],
        "output_config": output_config,
    }
    if profile.effort == "off":  # accepted by Haiku 5.5 at low/medium/high effort; Opus 5.5 rejects it
        kwargs["thinking"] = {"type": "disabled"}
    if profile.fast:
        kwargs["speed"] = "fast"
    if supports_fallbacks(profile.model):  # on a policy decline the API re-runs on a fallback model
        kwargs["betas"] = ["server-side-fallback-2026-07-01"]
        kwargs["fallbacks"] = "default"
    return kwargs


async def _anthropic_stream(images, profile, note, subject) -> AsyncIterator[tuple[str, object]]:
    import anthropic

    client = anthropic_client()
    buf, sent = "", False
    try:
        async with client.beta.messages.stream(**anthropic_request(images, profile, note, subject)) as stream:
            async for text in stream.text_stream:
                buf += text
                if not sent and (answers := scan_answers(buf)) is not None:
                    sent = True
                    yield "answers", answers
            message = await stream.get_final_message()
    except anthropic.APITimeoutError:
        yield "final", Final("timeout", profile.model, error="provider timeout")
        return
    except anthropic.RateLimitError:
        yield "final", Final("error", profile.model, error="rate limited (429)")
        return
    except anthropic.APIStatusError as exc:
        yield "final", Final("error", profile.model, error=f"provider error {exc.status_code}: {exc.message}"[:300])
        return
    except anthropic.APIConnectionError:
        yield "final", Final("error", profile.model, error="cannot reach the provider")
        return

    usage = message.usage
    final = Final(
        "ok",
        message.model,  # differs from the requested model after a fallback
        input_tokens=usage.input_tokens,
        output_tokens=usage.output_tokens,
        cost_usd=cost_usd(profile, message.model, usage.input_tokens, usage.output_tokens),
    )
    if message.stop_reason == "refusal":  # check before reading content
        final.status, final.error = "refused", "the model declined this request"
    elif message.stop_reason == "max_tokens":
        final.status, final.error = "error", "reply truncated (max_tokens)"
    else:
        try:
            final.data = parse_reply(buf)
        except ValueError as exc:
            final.status, final.error = "error", f"unparseable reply ({exc}): {buf[:300]}"
    yield "final", final


async def _anthropic_warm(schema: bool) -> None:
    client = anthropic_client()
    if not schema:
        await client.models.list(limit=1)  # free: opens or refreshes the connection
        return
    # One tiny billed request, so the schema's grammar is compiled before the first real ask.
    profile = config.profile_for(config.DEFAULT_DEADLINE)
    kwargs = anthropic_request([], profile, "There is no photo. Return empty lists.", None)
    async with client.beta.messages.stream(**kwargs) as stream:
        await stream.get_final_message()


# --------------------------------------------------- OpenAI-compatible (openai, openrouter, xai, agent)

_openai_client = None


def openai_client():
    global _openai_client
    if _openai_client is None:
        from openai import AsyncOpenAI

        _openai_client = AsyncOpenAI(
            base_url=config.BASE_URL,
            api_key=config.API_KEY or "not-needed",
            max_retries=1,
            timeout=max(config.DEADLINES) + config.GRACE,
            default_headers={"X-Title": "AskRelay"} if config.PROVIDER == "openrouter" else None,
        )
    return _openai_client


def openai_request(images: list[bytes], profile: Profile, note: str | None, subject: str | None) -> dict:
    """Keyword arguments for chat.completions.create(). Pure, so tests can check the shape."""
    schema_mode = config.STRUCTURED == "schema"
    parts: list[dict] = [{"type": "text", "text": note or "Answer the question(s) in the photo."}]
    for jpeg in images:
        url = "data:image/jpeg;base64," + base64.b64encode(jpeg).decode("ascii")
        parts.append({"type": "image_url", "image_url": {"url": url}})
    kwargs: dict = {
        "model": profile.model,
        "stream": True,
        "messages": [
            {"role": "system", "content": system_prompt(subject, in_prompt_schema=not schema_mode)},
            {"role": "user", "content": parts},
        ],
    }
    if schema_mode:
        kwargs["response_format"] = {
            "type": "json_schema",
            "json_schema": {"name": "quiz_answers", "schema": ANSWER_SCHEMA, "strict": True},
        }
    if config.PROVIDER != "agent":  # agents may not know the option
        kwargs["stream_options"] = {"include_usage": True}
    if profile.effort and profile.effort != "off":  # only when the profile names one: many models reject it
        kwargs["reasoning_effort"] = profile.effort
    return kwargs


async def _openai_stream(images, profile, note, subject) -> AsyncIterator[tuple[str, object]]:
    import openai

    buf, sent, usage, model, finish = "", False, None, profile.model, None
    try:
        stream = await openai_client().chat.completions.create(**openai_request(images, profile, note, subject))
        async for chunk in stream:
            if getattr(chunk, "usage", None):
                usage = chunk.usage
            if getattr(chunk, "model", None):
                model = chunk.model
            if not chunk.choices:
                continue
            finish = chunk.choices[0].finish_reason or finish
            text = getattr(chunk.choices[0].delta, "content", None)
            if text:
                buf += text
                if not sent and (answers := scan_answers(buf)) is not None:
                    sent = True
                    yield "answers", answers
    except openai.APITimeoutError:
        yield "final", Final("timeout", profile.model, error="provider timeout")
        return
    except openai.RateLimitError:
        yield "final", Final("error", profile.model, error="rate limited (429)")
        return
    except openai.APIStatusError as exc:
        yield "final", Final("error", profile.model, error=f"provider error {exc.status_code}: {exc.message}"[:300])
        return
    except openai.APIConnectionError:
        yield "final", Final("error", profile.model, error=f"cannot reach {config.BASE_URL}")
        return

    final = Final(
        "ok",
        model,
        input_tokens=getattr(usage, "prompt_tokens", None),
        output_tokens=getattr(usage, "completion_tokens", None),
        cost_usd=getattr(usage, "cost", None),  # OpenRouter reports it
    )
    if finish == "content_filter":
        final.status, final.error = "refused", "the provider filtered this request"
    elif finish == "length":
        final.status, final.error = "error", "reply truncated (length)"
    else:
        try:
            final.data = parse_reply(buf)
        except ValueError as exc:
            final.status, final.error = "error", f"unparseable reply ({exc}): {buf[:300]}"
    yield "final", final


# -------------------------------------------------------------------------------- fake

FAKE_TTFA_S = config.FAKE_TTFA_S  # tests change these to simulate a slow model
FAKE_REVIEW_S = config.FAKE_REVIEW_S


def fake_delays(note: str | None) -> tuple[float, float]:
    """A note such as "fake:ttfa=0.4,review=0.1" slows the fake model for one ask.

    It is how a black-box test, which cannot patch this module, gets a slow model.
    """
    delays = {"ttfa": FAKE_TTFA_S, "review": FAKE_REVIEW_S}
    if note and note.startswith("fake:"):
        for part in note[5:].split(","):
            name, _, value = part.partition("=")
            try:
                delays[name.strip()] = float(value)
            except ValueError:
                continue
    return delays["ttfa"], delays["review"]
_FAKE_BANK = [
    {
        "answer": "B",
        "review": {
            "kind": "mcq",
            "lang": "fr",
            "question_text": "Quelle est la capitale de l'Australie ?",
            "choices": [
                {"label": "A", "text": "Sydney", "key_error": "plus grande ville, pas la capitale"},
                {"label": "B", "text": "Canberra", "key_error": ""},
                {"label": "C", "text": "Melbourne", "key_error": "ancienne capitale provisoire"},
                {"label": "D", "text": "Perth", "key_error": "capitale d'un État, pas du pays"},
            ],
            "answer_text": "Canberra",
            "accepted": [],
            "explanation": "Canberra est la capitale fédérale de l'Australie depuis 1913.",
        },
    },
    {
        "answer": "Au",
        "review": {
            "kind": "blank",
            "lang": "en",
            "question_text": "The chemical symbol for gold is ___.",
            "choices": [],
            "answer_text": "Au",
            "accepted": ["AU"],
            "explanation": "Au comes from the Latin word aurum.",
        },
    },
    {
        "answer": "C",
        "review": {
            "kind": "mcq",
            "lang": "en",
            "question_text": "Which number comes next: 2, 6, 12, 20, ...?",
            "choices": [
                {"label": "A", "text": "24", "key_error": "adds 4 again instead of 10"},
                {"label": "B", "text": "28", "key_error": "adds 8, repeating the last step"},
                {"label": "C", "text": "30", "key_error": ""},
                {"label": "D", "text": "32", "key_error": "adds 12, skipping a step"},
            ],
            "answer_text": "30",
            "accepted": [],
            "explanation": "The differences are 4, 6, 8, so the next is 10: 20 + 10 = 30.",
        },
    },
    {
        "answer": "Molière",
        "review": {
            "kind": "blank",
            "lang": "fr",
            "question_text": "« Le Malade imaginaire » a été écrit par ___.",
            "choices": [],
            "answer_text": "Molière",
            "accepted": ["Moliere", "Jean-Baptiste Poquelin"],
            "explanation": "Molière a écrit cette comédie-ballet en 1673.",
        },
    },
]
_fake_counter = 0


async def _fake_stream(images, profile, note, subject) -> AsyncIterator[tuple[str, object]]:
    global _fake_counter
    picks = []
    for _ in images:
        picks.append(_FAKE_BANK[_fake_counter % len(_FAKE_BANK)])
        _fake_counter += 1
    ttfa_s, review_s = fake_delays(note)
    await asyncio.sleep(ttfa_s)
    answers = [{"answer": p["answer"], "confidence": 0.9} for p in picks]
    yield "answers", answers
    await asyncio.sleep(review_s)
    data = {"answers": answers, "reviews": [p["review"] for p in picks], "issues": []}
    yield "final", Final("ok", "fake", data=data, input_tokens=0, output_tokens=0, cost_usd=0.0)


# ---------------------------------------------------------------------------- dispatch


def stream_answer(images: list[bytes], profile: Profile, note: str | None, subject: str | None):
    """Async generator: ("answers", list) as early as possible, then ("final", Final)."""
    if config.PROVIDER == "fake":
        return _fake_stream(images, profile, note, subject)
    if config.PROVIDER == "anthropic":
        return _anthropic_stream(images, profile, note, subject)
    return _openai_stream(images, profile, note, subject)


_last_warm = 0.0


async def warm(startup: bool = False) -> None:
    """Keep the provider connection open. At most one real attempt every 20 s. Never raises."""
    global _last_warm
    if config.WARM == "off" or config.PROVIDER == "fake":
        return
    now = time.monotonic()
    if not startup and now - _last_warm < 20:
        return
    _last_warm = now
    try:
        if config.PROVIDER == "anthropic":
            await _anthropic_warm(schema=startup and config.WARM == "schema" and config.STRUCTURED == "schema")
        else:
            await openai_client().models.list()
    except Exception as exc:  # warming is best effort; the real call reports real errors
        log.info("warm-up failed: %s", type(exc).__name__)
