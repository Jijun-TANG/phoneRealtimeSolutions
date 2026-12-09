"""Who is calling: the signed user token. The single place a token is checked."""
from __future__ import annotations

import asyncio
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


# app.account and app.pair change users from another process, where forget() cannot reach. So a
# token the cached row refuses makes this relay read the row once more: a new token (pairing
# again, a reset from the command line) and an account enabled again work on the next request.
# At most one such read a second per user id, shared by the requests that arrive together: a
# flood of forged tokens costs one read a second. `disable` and `--revoke` still wait for the
# cached row to expire (30 s): nothing makes the relay doubt a token the cached row accepts.
RECHECK_EVERY_S = 1.0
_rechecked: dict[UUID, float] = {}  # when a refused token last made this relay read the user's row again
_recheck_lock = asyncio.Lock()


def _accepts(row: dict | None, user_id: UUID, signature: str) -> bool:
    if row is None or row["revoked_at"] is not None:
        return False
    expected = config.make_token(user_id, row["token_version"]).partition(".")[2]
    return hmac.compare_digest(signature.encode(), expected.encode())  # bytes: a str that is not ASCII raises


async def _recheck(user_id: UUID) -> dict | None:
    async with _recheck_lock:
        if time.monotonic() - _rechecked.get(user_id, float("-inf")) < RECHECK_EVERY_S:
            return await _user_row(user_id)  # read a moment ago, for a request that came with this one
        seen = _forgets
        row = await store.get_user(user_id)
        now = time.monotonic()
        for user, at in list(_rechecked.items()):
            if now - at >= RECHECK_EVERY_S:
                del _rechecked[user]  # only the last second is ever needed
        _rechecked[user_id] = now
        if seen == _forgets:
            _user_cache[user_id] = (now, row)
        return row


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
    hit = _user_cache.get(user_id)
    cached = bool(hit and time.monotonic() - hit[0] < USER_CACHE_S)
    row = await _user_row(user_id)
    if not _accepts(row, user_id, signature):
        if not cached:  # the database itself said no, just now
            raise denied
        row = await _recheck(user_id)
        if not _accepts(row, user_id, signature):
            raise denied
    return User(user_id, row["name"])
