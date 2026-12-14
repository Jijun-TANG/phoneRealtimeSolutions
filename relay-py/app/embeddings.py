"""The embedding model: a sentence in, the vector that stands for its meaning out."""

from __future__ import annotations

import asyncio
import hashlib
import math
import re
from typing import TYPE_CHECKING

from . import config

if TYPE_CHECKING:
    from fastembed import TextEmbedding

_embedder: TextEmbedding | None = None


def _fake_embed(text: str) -> list[float]:
    """Turn a text into a bag-of-words vector, always the same one. For tests (EMBED_MODEL=fake): no model download.

    Args:
        text (str): The sentence.

    Returns:
        list[float]: A unit vector of EMBED_DIM numbers, all zero for a text without a word.
    """
    vec = [0.0] * config.EMBED_DIM
    for word in re.findall(r"\w+", text.casefold()):
        vec[int(hashlib.md5(word.encode()).hexdigest(), 16) % config.EMBED_DIM] += 1.0
    norm = math.sqrt(sum(x * x for x in vec)) or 1.0
    return [x / norm for x in vec]


def _embed_sync(texts: list[str]) -> list[list[float]]:
    """Embed texts on the calling thread. The first call loads the model, and downloads it when it is not on disk.

    Args:
        texts (list[str]): The sentences.

    Returns:
        list[list[float]]: One vector per text, in the same order.
    """
    global _embedder
    if config.EMBED_MODEL == "fake":
        return [_fake_embed(t) for t in texts]
    if _embedder is None:
        from fastembed import TextEmbedding  # imported late: loading the model takes a moment

        _embedder = TextEmbedding(config.EMBED_MODEL)
    return [vector.tolist() for vector in _embedder.embed(texts)]


async def embed(texts: list[str]) -> list[list[float]]:
    """Embed texts on a thread: the model would block the event loop.

    Args:
        texts (list[str]): The sentences, in any of the model's languages.

    Returns:
        list[list[float]]: One vector per text, in the same order.
    """
    return await asyncio.to_thread(_embed_sync, texts)
