"""The fake model (LLM_PROVIDER=fake): canned questions, no network, no cost."""

from __future__ import annotations

import asyncio
from collections.abc import AsyncIterator

from .. import config
from ..config import Profile
from .reply import Final

FAKE_TTFA_S = config.FAKE_TTFA_S  # tests change these to simulate a slow model
FAKE_REVIEW_S = config.FAKE_REVIEW_S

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


def fake_delays(note: str | None) -> tuple[float, float]:
    """Read the two delays of the fake model, which a note such as "fake:ttfa=0.4,review=0.1" changes for one ask.

    It is how a black-box test, which cannot patch this module, gets a slow model.

    `fake_stream` reads the delays at the start of each ask. A test in the same process can change `FAKE_TTFA_S`
    instead, for all asks at once; one that talks to a relay over HTTP writes the delay into the `note` of its ask. The
    app never sends such a note by accident, because `AskNote` begins every note with a sentence of its own. The fake
    model of the Rust relay reads the note by the same rule, so one test can run against both.

    Args:
        note (str | None): The note of the ask. One that does not start with "fake:" changes nothing.

    Returns:
        tuple[float, float]: Seconds until the answers, then from there to the review.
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


async def fake_stream(
    images: list[bytes], profile: Profile, note: str | None, subject: str | None
) -> AsyncIterator[tuple[str, object]]:
    """Answer each photo with the next question of the bank, in turn over all asks.

    `stream_answer` gives this to `run_ask` when `LLM_PROVIDER=fake`. For `run_ask` it is a model like any other: the
    events, the rows and the photos take their normal way. The questions are picked before the first wait, so asks that
    arrive together each get their turn in the bank. Both delays are sleeps on the event loop (the one thread on which
    all requests take turns), so any number of asks can wait side by side, and `watch_deadline` can fire meanwhile.

    Args:
        images (list[bytes]): The photos: only their number counts.
        profile (Profile): Not used.
        note (str | None): May change the delays (fake_delays), or ask for a failure: "fake:fail".
        subject (str | None): Not used.

    Yields:
        tuple[str, object]: ("answers", list) after the first delay, ("final", Final) after the second. Only the
            final one, an error, when the note asks for a failure.
    """
    global _fake_counter
    picks = []
    for _ in images:
        picks.append(_FAKE_BANK[_fake_counter % len(_FAKE_BANK)])
        _fake_counter += 1
    ttfa_s, review_s = fake_delays(note)
    await asyncio.sleep(ttfa_s)
    if note and note.startswith("fake:") and "fail" in note:
        yield "final", Final("error", "fake", error="the fake model failed, as asked")
        return
    answers = [{"answer": p["answer"], "confidence": 0.9} for p in picks]
    yield "answers", answers
    await asyncio.sleep(review_s)
    data = {"answers": answers, "reviews": [p["review"] for p in picks], "issues": []}
    yield "final", Final("ok", "fake", data=data, input_tokens=0, output_tokens=0, cost_usd=0.0)
