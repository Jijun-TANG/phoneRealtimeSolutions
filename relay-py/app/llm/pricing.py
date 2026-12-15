"""What a model call costs."""

from __future__ import annotations

from ..config import Profile

# USD per million tokens (input, output). Used for llm_calls.cost_usd.
PRICES = {
    "claude-opus-5-5": (4.0, 20.0),
    "claude-sonnet-5-5": (2.0, 10.0),
    "claude-haiku-5-5": (0.10, 0.50),
    "claude-fable-5-2": (8.0, 40.0),
    "claude-opus-5": (5.0, 25.0),
    "claude-opus-4-8": (5.0, 25.0),
}


def cost_usd(profile: Profile, model: str, tokens_in: int | None, tokens_out: int | None) -> float | None:
    """Compute what one call cost.

    `anthropic_stream` calls this once a reply has ended, also when it was a refusal or was cut off. The sum travels in
    the `Final` through `_call_row` into `llm_calls`, and `session_summary`, a query stored in the database, adds it up
    for each session. When no whole reply has come, after a timeout or an error of the provider, nobody calls it, and
    the row has no cost. `relay-rs/src/llm/claude.rs` has a copy of `PRICES` for the asks of the Rust relay, so a new
    price goes into both.

    Args:
        profile (Profile): What was asked for: only its fast mode counts here.
        model (str): The model that answered.
        tokens_in (int | None): None: the provider did not say.
        tokens_out (int | None): The same, thinking included.

    Returns:
        float | None: US dollars. None: the price or the tokens are not known.
    """
    price = PRICES.get(model)
    if price is None or tokens_in is None or tokens_out is None:
        return None
    factor = 2.0 if profile.fast else 1.0  # fast mode is billed at twice the standard rate
    return round(factor * (tokens_in * price[0] + tokens_out * price[1]) / 1e6, 6)
