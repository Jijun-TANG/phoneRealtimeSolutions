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
    """The user behind a request whose token was accepted. `name` is what the logs show."""

    id: UUID
    name: str
    # The token_version the token was signed with: a write that hands out a sign-in checks that it is still current.
    version: int = 0


_user_cache: dict[UUID, tuple[float, dict | None]] = {}
USER_CACHE_S = 30.0
_forgets = 0  # counts forget() calls: see _user_row


async def _user_row(user_id: UUID) -> dict | None:
    """Get a user's row, from memory when it was read less than USER_CACHE_S ago.

    `current_user` asks this for every request that carries a token, so most of them wait for no database. `_recheck`
    asks it as well, when another request has read the row a moment ago. While the row is on its way from the table
    `users`, another request can call `forget`: the row then serves this one request and is not kept. All of it runs on
    one event loop, the one thread on which requests take turns, so the cache needs no lock. The Rust relay has a cache
    of its own in `relay-rs/src/auth.rs`.

    Args:
        user_id (UUID): Whose row. An id that does not exist is remembered as well.

    Returns:
        dict | None: Id, name, token_version and revoked_at. None: there is no such user.
    """
    hit = _user_cache.get(user_id)
    if hit and time.monotonic() - hit[0] < USER_CACHE_S:
        return hit[1]
    seen = _forgets
    row = await store.accounts.get_user(user_id)
    if seen == _forgets:  # a row read before a forget() is not kept after it: it may be the old one
        _user_cache[user_id] = (time.monotonic(), row)
    return row


def forget(user_id: UUID) -> None:
    """Drop the cached row of a user.

    Call it after every token_version bump and after a deletion: the old token then dies, and the new
    one works, on this relay's very next request.

    The routes that end old tokens call this as soon as the database has the change: `change_password`, `rotate`,
    `email_reset`, `delete`, and `_identity_sign_in` after the link of a mail. `signed_in` calls it before each token it
    hands out, because `app.account` or `app.pair` may have changed the user from another process. Counting `_forgets`
    up also reaches a `_user_row` or `_recheck` that is reading the old row at this very moment: it will not keep it.
    The Rust relay hears nothing of all this, so an old token can work there until its own copy of the row is 30 seconds
    old.

    Args:
        user_id (UUID): Whose row has just changed.
    """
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
    """Check a token's signature against the user's row. A missing or disabled user is refused.

    `current_user` asks this with the remembered row first, and once more with a fresh one when the answer was no.
    `make_token` signs the id and the `token_version` of the row again, and only the two signatures are compared, so the
    relay stores no token at all. That is also how raising `token_version` ends every older token: its signature no
    longer fits. The comparison takes equally long however much of a guess is right, and so gives no hint.

    Args:
        row (dict | None): The user's row, from the cache or the database.
        user_id (UUID): The id the token carries.
        signature (str): The part of the token after the dot.

    Returns:
        bool: True when this relay signed the token for the row's token_version.
    """
    if row is None or row["revoked_at"] is not None:
        return False
    expected = config.make_token(user_id, row["token_version"]).partition(".")[2]
    return hmac.compare_digest(signature.encode(), expected.encode())  # bytes: a str that is not ASCII raises


async def _recheck(user_id: UUID) -> dict | None:
    """Read a user's row again because the cached one refused a token.

    Once per RECHECK_EVERY_S at most for one user: requests that arrive together share the read.

    `current_user` comes here because `app.account` or `app.pair` may have changed the user from another process, where
    `forget` cannot reach. One request reads the table `users` while it holds `_recheck_lock`. The others wait for the
    lock, then see in `_rechecked` that the row was just read, and take it from `_user_row`. The lock is one for all
    users, so refused requests wait for each other, but a token that the remembered row accepts never comes here and
    never waits.

    Args:
        user_id (UUID): The id the refused token carries.

    Returns:
        dict | None: The row as it is now, or as it was read a moment ago. None: there is no such user.
    """
    async with _recheck_lock:
        if time.monotonic() - _rechecked.get(user_id, float("-inf")) < RECHECK_EVERY_S:
            return await _user_row(user_id)  # read a moment ago, for a request that came with this one
        seen = _forgets
        row = await store.accounts.get_user(user_id)
        now = time.monotonic()
        for user, at in list(_rechecked.items()):
            if now - at >= RECHECK_EVERY_S:
                del _rechecked[user]  # only the last second is ever needed
        _rechecked[user_id] = now
        if seen == _forgets:
            _user_cache[user_id] = (now, row)
        return row


async def current_user(authorization: str | None = Header(None)) -> User:
    """Verify the signed token of a request. Fails closed: anything unexpected is a 401.

    FastAPI runs this before the handler of each route that asks for it with `Depends`; the account routes come through
    `caller`, which also notes the user for the log. For an ask the whole upload has been read by then, so the time of
    the check is part of `pre_model_us`. As a rule the row is in memory and nothing is waited for. A row that is 30
    seconds old is read again, and a refusal that rests on a remembered row leads to one more look through `_recheck`.
    Behind the Rust relay it sees the header that the phone sent, because `proxy` passes it on unchanged. The requests
    that the Rust relay answers itself are checked there, by the `current_user` of `relay-rs/src/auth.rs`.

    Args:
        authorization (str | None): The Authorization header, `Bearer <token>`.

    Returns:
        User: Who is calling.

    Raises:
        HTTPException: 401, with one sentence whatever was wrong.
    """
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
    return User(user_id, row["name"], row["token_version"])
