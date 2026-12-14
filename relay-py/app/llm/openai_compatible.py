"""Every other provider (openai, openrouter, xai, agent), through the openai SDK."""

from __future__ import annotations

import base64
from collections.abc import AsyncIterator
from typing import TYPE_CHECKING

from .. import config
from ..config import Profile
from .prompt import ANSWER_SCHEMA, system_prompt
from .reply import Final, parse_reply, scan_answers

if TYPE_CHECKING:
    from openai import AsyncOpenAI

_openai_client: AsyncOpenAI | None = None


def openai_client() -> AsyncOpenAI:
    """Return the one SDK client, made at the first call: a relay on another provider never loads the SDK.

    Returns:
        AsyncOpenAI: A client for config.BASE_URL, which may be an agent on this machine that wants no key. It retries
            once.
    """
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
    """Build the keyword arguments for chat.completions.create(). Pure, so tests can check the shape.

    Args:
        images (list[bytes]): The JPEGs, in page order.
        profile (Profile): The model and, when it names one other than `off`, the effort. Fast mode is not sent.
        note (str | None): What the person typed. None: a standard sentence takes its place.
        subject (str | None): What the session is about, for the system prompt.

    Returns:
        dict: The arguments. Options a provider may not know are left out.
    """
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


async def openai_stream(
    images: list[bytes], profile: Profile, note: str | None, subject: str | None
) -> AsyncIterator[tuple[str, object]]:
    """Ask an OpenAI-compatible model and pass its answers on before the reviews are written.

    The errors named below end in a Final. Any other is raised, such as an error event in the middle of the stream
    (a bare openai.APIError).

    Args:
        images (list[bytes]): The JPEGs, in page order.
        profile (Profile): The model and the effort for this deadline.
        note (str | None): What the person typed beside the photo.
        subject (str | None): What the session is about.

    Yields:
        tuple[str, object]: ("answers", list) once, when the array closes, then ("final", Final).
    """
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
