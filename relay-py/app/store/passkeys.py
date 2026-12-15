"""The passkeys of an account."""

from __future__ import annotations

from uuid import UUID

from . import db
from .db import _one


async def passkey(credential_id: str) -> dict | None:
    """Read a stored passkey with what an assertion is checked against.

    `passkey_login` calls this after it has read what the browser has signed. It hands the row from the table `passkeys`
    to `passkey_assertion` in `app/signin/passkeys.py`, which checks the signature with the key in it. Nobody is signed
    in at this point, and knowing an id opens nothing. When there is no such passkey, the person gets the same refusal
    as for a wrong signature.

    Args:
        credential_id (str): The id the browser sent, base64url, not yet trusted.

    Returns:
        dict | None: The passkey, its owner, host, key and counter. None: no such passkey.
    """
    if "\x00" in credential_id:  # no text column holds a NUL: Postgres refuses the query itself
        return None
    return await _one(
        "select credential_id, user_id, rp_id, public_key, alg, sign_count from passkeys where credential_id = %s",
        (credential_id,),
    )


async def insert_passkey(
    user_id: UUID, credential_id: str, rp_id: str, public_key: bytes, alg: int, sign_count: int, name: str, limit: int
) -> str:
    """Add a passkey to a user.

    `add_passkey` calls this last, when what the browser has made is checked and the challenge is spent. The route has
    counted the passkeys before, for an early refusal, but only the count in here is safe: a second request for the same
    user waits at the lock until the first one is through. The word that comes back decides the reply of the route,
    which then loads the account again to show the new list.

    Args:
        user_id (UUID): Its owner.
        credential_id (str): The id the authenticator gave it, base64url.
        rp_id (str): The host it was made for.
        public_key (bytes): SubjectPublicKeyInfo, DER.
        alg (int): The COSE number of its algorithm: -7 (ES256) or -257 (RS256).
        sign_count (int): The counter it starts from.
        name (str): What the user calls it.
        limit (int): The most passkeys a user may have.

    Returns:
        str: 'ok', or what refused it: 'exists' (this credential is already registered, here or on another account),
            'too_many' (the user has `limit`), 'gone' (no such user).
    """
    async with db.pool.connection() as conn, conn.transaction():
        # The row lock: two additions at once count each other.
        cur = await conn.execute("select 1 from users where id = %s for update", (user_id,))
        if await cur.fetchone() is None:
            return "gone"
        cur = await conn.execute("select count(*) as n from passkeys where user_id = %s", (user_id,))
        if (await cur.fetchone())["n"] >= limit:
            return "too_many"
        cur = await conn.execute(
            "insert into passkeys (credential_id, user_id, rp_id, public_key, alg, sign_count, name) "
            "values (%s, %s, %s, %s, %s, %s, %s) on conflict do nothing returning credential_id",
            (credential_id, user_id, rp_id, public_key, alg, sign_count, name),
        )
        return "ok" if await cur.fetchone() else "exists"


async def passkey_used(credential_id: str, sign_count: int) -> bool:
    """Remember a sign-in with this passkey: its counter and the moment.

    ONE statement that also holds the counter rule, so of two requests bringing the same assertion one gets False.
    A passkey that does not count (always 0) passes every time: there, only the spent challenge stops the second.

    `passkey_login` calls this when the signature has held and the challenge is spent, and goes on to the token only
    after a True. The moment written here is the last use that the page shows beside the passkey. Postgres runs two such
    updates of one row one after the other, so the second already meets the counter of the first.

    Args:
        credential_id (str): The passkey that signed in.
        sign_count (int): The counter in its assertion.

    Returns:
        bool: False when the counter did not grow, or the passkey is gone.
    """
    row = await _one(
        "update passkeys set sign_count = %(n)s, last_used_at = now() where credential_id = %(id)s "
        "and (sign_count < %(n)s or (sign_count = 0 and %(n)s = 0)) returning credential_id",
        {"id": credential_id, "n": sign_count},
    )
    return row is not None


async def delete_passkey(user_id: UUID, credential_id: str) -> bool:
    """Remove a passkey of this user.

    `remove_passkey` calls this when somebody takes a passkey off the list on the page. The id of the user is part of
    the condition, so nobody can remove the passkey of somebody else. From then on `passkey` finds nothing when a
    browser tries to sign in with it. A password reset does not come here: `reset_password` deletes all passkeys of the
    user in its own transaction.

    Args:
        user_id (UUID): Who removes it.
        credential_id (str): The id in the request's path.

    Returns:
        bool: False when the user has no such passkey.
    """
    if "\x00" in credential_id:  # as in passkey(): asked for by a path, which can carry %00
        return False
    row = await _one(
        "delete from passkeys where credential_id = %s and user_id = %s returning credential_id",
        (credential_id, user_id),
    )
    return row is not None
