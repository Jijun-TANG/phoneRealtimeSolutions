"""Claude, through the official anthropic SDK. The rules for these requests are in CLAUDE.md, "Claude API rules"."""

from __future__ import annotations

import base64
from collections.abc import AsyncIterator
from typing import TYPE_CHECKING

from .. import config
from ..config import Profile
from .pricing import cost_usd
from .prompt import ANSWER_SCHEMA, system_prompt
from .reply import Final, parse_reply, scan_answers

if TYPE_CHECKING:
    from anthropic import AsyncAnthropic

MAX_TOKENS = 16000  # a backstop: thinking counts toward it, so never lowball

_anthropic_client: AsyncAnthropic | None = None


def supports_fallbacks(model: str) -> bool:
    """Say whether a Claude model has server-side refusal fallbacks. Haiku 5.5 has none.

    `anthropic_request` asks this for each request, about the model that the deadline has chosen. After a yes, Claude
    may hand a refused request to another model by itself, and `anthropic_stream` finds out from the reply which one has
    answered. The Rust relay keeps the same list in `relay-rs/src/llm/claude.rs`, so a new family of models goes into
    both.

    Args:
        model (str): The model's id.

    Returns:
        bool: True when the request may carry `fallbacks`.
    """
    return model.startswith(("claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"))


def anthropic_client() -> AsyncAnthropic:
    """Return the one SDK client, made at the first call: a relay on another provider never loads the SDK.

    `anthropic_stream` and `anthropic_warm` take the client from here, so a connection that the warm-up has opened is
    there for the next ask. As a rule `warm` is the first to need it, at the start of the relay. Nothing is awaited
    while the client is made, so on the one event loop (the thread on which all requests take turns) two calls can never
    make two. All asks that run at the same time share it and its connections.

    Returns:
        AsyncAnthropic: It retries once. It gives up on a connection that is not open after 5 s, or that is silent for
            the longest deadline plus config.GRACE (90 s by default).
    """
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
    """Build the keyword arguments for client.beta.messages.stream(). Pure, so tests can check the shape.

    `claude_body` in relay-rs/src/llm/claude.rs builds the same body: change both together.

    `anthropic_stream` calls this when an ask begins, and the SDK, the official library for Claude, sends the result.
    `anthropic_warm` calls it without a photo, so the schema that Claude prepares at the start is the very one that the
    asks send later. The photos are turned into text here, on the event loop and after `run_ask` has taken
    `pre_model_us`: the work counts as time of the model. `system_prompt` adds the text that every provider gets.

    Args:
        images (list[bytes]): The JPEGs. More than one: each gets its page number in front.
        profile (Profile): The model, its effort, and fast mode.
        note (str | None): What the person typed. None: a standard sentence takes its place.
        subject (str | None): What the session is about, for the system prompt.

    Returns:
        dict: The arguments, the schema in the order it is written.
    """
    content: list[dict] = []
    for page, jpeg in enumerate(images, 1):
        if len(images) > 1:
            content.append({"type": "text", "text": f"Page {page}"})
        content.append(
            {
                "type": "image",
                "source": {
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": base64.b64encode(jpeg).decode("ascii"),
                },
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


async def anthropic_stream(
    images: list[bytes], profile: Profile, note: str | None, subject: str | None
) -> AsyncIterator[tuple[str, object]]:
    """Ask Claude and pass its answers on before the reviews are written.

    The errors named below end in a Final. Any other is raised, such as a connection that breaks or falls silent in
    the middle of the stream, which the SDK does not wrap.

    `stream_answer` hands this generator, a function that delivers its results one by one, to `run_ask`. Each piece of
    text from Claude goes through `scan_answers`, and the answers are delivered the moment they are complete: this code
    stands still until `run_ask` has put them on their way to the phone. The rest is only collected; `parse_reply` reads
    it when Claude has ended in the normal way. The last thing delivered is the `Final`, with the price from `cost_usd`,
    and `run_ask` turns it into a row of `llm_calls`. When the time is up, `run_ask` cancels the wait in here, and the
    stream to Claude is closed. The Rust relay does the same work without the SDK, in `relay-rs/src/llm/claude.rs`.

    Args:
        images (list[bytes]): The JPEGs, in page order.
        profile (Profile): The model and the effort for this deadline.
        note (str | None): What the person typed beside the photo.
        subject (str | None): What the session is about.

    Yields:
        tuple[str, object]: ("answers", list) once, when the array closes, then ("final", Final).
    """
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


async def anthropic_warm(schema: bool) -> None:
    """Open or refresh the connection to the API, free of charge unless the schema is asked for.

    Only `warm` calls this, always in a task that nobody waits for; an error goes up to it and ends as a line in the
    log. The client is that of `anthropic_client`, so the next `anthropic_stream` finds the connection open. The billed
    request goes out only at the start of this relay, and only with `LLM_WARM=schema`. That is so even when the Rust
    relay answers the asks, because that one opens its own connection and never has the schema compiled.

    Args:
        schema (bool): True: send the one billed request that has the schema compiled.
    """
    client = anthropic_client()
    if not schema:
        await client.models.list(limit=1)  # free: opens or refreshes the connection
        return
    # One tiny billed request, so the schema's grammar is compiled before the first real ask.
    profile = config.profile_for(config.DEFAULT_DEADLINE)
    kwargs = anthropic_request([], profile, "There is no photo. Return empty lists.", None)
    async with client.beta.messages.stream(**kwargs) as stream:
        await stream.get_final_message()
