"""The model call: which backend answers, and keeping its connection warm.

stream_answer() yields ("answers", list) once, as soon as the model has finished the
"answers" array, then ("final", Final) with the parsed reply, usage and status.
"""

from __future__ import annotations

import logging
import time
from collections.abc import AsyncIterator

from .. import config
from ..config import Profile
from . import claude, fake, openai_compatible
from .reply import Final

__all__ = ["Final", "stream_answer", "warm"]

log = logging.getLogger("relay.llm")

_last_warm = 0.0  # time.monotonic() of the last attempt


def stream_answer(
    images: list[bytes], profile: Profile, note: str | None, subject: str | None
) -> AsyncIterator[tuple[str, object]]:
    """Ask the configured model about the photos of one ask.

    An error the backend knows comes as the Final, perhaps without any answers before it. Any other is raised, and
    run_ask ends the ask on it.

    Args:
        images (list[bytes]): The JPEGs, in page order.
        profile (Profile): The model and the effort for this deadline.
        note (str | None): What the person typed beside the photo.
        subject (str | None): What the session is about.

    Returns:
        AsyncIterator[tuple[str, object]]: ("answers", list) as early as possible, then ("final", Final).
    """
    if config.PROVIDER == "fake":
        return fake.fake_stream(images, profile, note, subject)
    if config.PROVIDER == "anthropic":
        return claude.anthropic_stream(images, profile, note, subject)
    return openai_compatible.openai_stream(images, profile, note, subject)


async def warm(startup: bool = False) -> None:
    """Keep the provider connection open. At most one real attempt every 20 s. Never raises.

    Does nothing with LLM_WARM=off or the fake model.

    Args:
        startup (bool): The relay is starting: the 20 s do not count, and with LLM_WARM=schema Claude gets its one
            billed request.
    """
    global _last_warm
    if config.WARM == "off" or config.PROVIDER == "fake":
        return
    now = time.monotonic()
    if not startup and now - _last_warm < 20:
        return
    _last_warm = now
    try:
        if config.PROVIDER == "anthropic":
            await claude.anthropic_warm(schema=startup and config.WARM == "schema" and config.STRUCTURED == "schema")
        else:
            await openai_compatible.openai_client().models.list()
    except Exception as exc:  # warming is best effort; the real call reports real errors
        log.info("warm-up failed: %s", type(exc).__name__)
