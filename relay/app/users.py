"""Who is calling: the signed user token. The single place a token is checked."""
from __future__ import annotations

import hmac
import time
from dataclasses import dataclass
from uuid import UUID

from fastapi import Header, HTTPException

from . import config, store


@dataclass(frozen=True)
class User:
    id: UUID
    name: str


_user_cache: dict[UUID, tuple[float, dict | None]] = {}
USER_CACHE_S = 30.0
_forgets = 0  # counts forget() calls: see _user_row


async def _user_row(user_id: UUID) -> dict | None:
    hit = _user_cache.get(user_id)
    if hit and time.monotonic() - hit[0] < USER_CACHE_S:
        return hit[1]
    seen = _forgets
    row = await store.get_user(user_id)
    if seen == _forgets:  # a row read before a forget() is not kept after it: it may be the old one
        _user_cache[user_id] = (time.monotonic(), row)
    return row


def forget(user_id: UUID) -> None:
    """Drop the cached row. Call it after every token_version bump and after a deletion: the old
    token then dies, and the new one works, on this relay's very next request."""
    global _forgets
    _forgets += 1
    _user_cache.pop(user_id, None)


async def current_user(authorization: str | None = Header(None)) -> User:
    """Verify the signed token. Fails closed: anything unexpected is a 401."""
    denied = HTTPException(status_code=401, detail="missing or invalid token")
    if not authorization or not authorization.lower().startswith("bearer "):
        raise denied
    uid_hex, _, signature = authorization[7:].strip().partition(".")
    try:
        user_id = UUID(hex=uid_hex)
    except ValueError:
        raise denied from None
    row = await _user_row(user_id)
    if row is None or row["revoked_at"] is not None:
        raise denied
    expected = config.make_token(user_id, row["token_version"]).partition(".")[2]
    if not hmac.compare_digest(signature.encode(), expected.encode()):  # bytes: a str that is not ASCII raises
        raise denied
    return User(user_id, row["name"])
