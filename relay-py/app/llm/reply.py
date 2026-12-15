"""Reading a reply: the answers as soon as they are complete, the whole of it once it has ended."""

from __future__ import annotations

import json
from dataclasses import dataclass


@dataclass
class Final:
    """How one model call ended, with the parsed reply when there is one."""

    status: str  # ok | refused | error | timeout
    model: str
    data: dict | None = None  # {"answers": [...], "reviews": [...], "issues": [...]}
    input_tokens: int | None = None
    output_tokens: int | None = None
    cost_usd: float | None = None
    error: str | None = None


def scan_answers(buf: str) -> list | None:
    """Find the "answers" array as soon as it is complete in a partial JSON reply.

    `anthropic_stream` and `openai_stream` call this after every new piece of text until it finds something. Then
    `run_ask` sends the answers to the phone, while the model still writes the reviews. Nothing is remembered between
    two calls, so asks that run at the same time cannot disturb each other. If it never finds the array, the answers
    only come later: `run_ask` takes them from what `parse_reply` has read. The Rust relay has the same scanner, and
    both are tested with the cases of `shared/scanner_cases.json`.

    Args:
        buf (str): The reply so far.

    Returns:
        list | None: The array. None: not complete yet, or not readable.
    """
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
    """Parse the model's JSON reply. Tolerates code fences or prose around the object.

    `anthropic_stream` and `openai_stream` call this once, after the last piece of text, unless the reply ended in a
    refusal or at the token limit: such a reply is never read. A stream that ends without any stop reason is read all
    the same, while the Rust relay counts it as an error. The result goes to `run_ask` in the `Final`, and
    `build_questions` makes questions of it. When it raises, the backend reports an error with the first 300 characters
    of the reply, which end up in `llm_calls`. No other reply is ever stored as the model wrote it.

    Args:
        text (str): The whole reply.

    Returns:
        dict: The object, its fields not checked.

    Raises:
        ValueError: There is no JSON object in it, or it is malformed.
    """
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end <= start:
        raise ValueError("no JSON object in the reply")
    data = json.loads(text[start : end + 1])
    if not isinstance(data, dict):
        raise ValueError("the reply is not a JSON object")
    return data
