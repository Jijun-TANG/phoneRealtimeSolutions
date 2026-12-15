"""What every backend sends: the system prompt and the answer schema, both from shared/."""

from __future__ import annotations

import json

from .. import config

SYSTEM_PROMPT = (config.ROOT / "shared" / "system_prompt.txt").read_text(encoding="utf-8").strip()
ANSWER_SCHEMA: dict = json.loads((config.ROOT / "shared" / "answer_schema.json").read_text(encoding="utf-8"))


def system_prompt(subject: str | None, in_prompt_schema: bool) -> str:
    """Write the system prompt: the shared text, then what this relay and this session add.

    `anthropic_request` and `openai_request` call this for every ask, so each model gets the same instructions. The
    subject has come a long way by then: the app sends it when it opens a session, `precheck` reads it from the row, and
    `run_ask` passes it on. The shared text and the schema are read from disk once, when the relay starts, so a change
    in `shared/` needs a restart. The Rust relay builds its prompt from the same two files, with the same lines behind
    them.

    Args:
        subject (str | None): What the session is about.
        in_prompt_schema (bool): True: spell the schema out, for a provider that takes none (LLM_STRUCTURED=prompt).

    Returns:
        str: The parts, each from a new line.
    """
    parts = [SYSTEM_PROMPT]
    if config.REPLY_LANGUAGE:
        parts.append(f"Answer in {config.REPLY_LANGUAGE}.")
    if subject:
        parts.append(f"Subject: {subject}.")
    if in_prompt_schema:
        parts.append("The JSON must match this schema exactly:\n" + json.dumps(ANSWER_SCHEMA))
    return "\n".join(parts)
