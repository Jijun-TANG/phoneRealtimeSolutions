"""One-time codes (invite, reset, app), stored hashed."""

from __future__ import annotations

from uuid import UUID

from .db import _one, _run

# ONE statement: of two requests that bring the same code, exactly one gets a row back.
CONSUME_CODE = (
    "update auth_codes set used_at = now() where code_hash = %s and kind = %s and used_at is null "
    "and expires_at > now() returning email, user_id, challenge"
)


async def insert_code(
    code_hash: str,
    kind: str,
    ttl_s: float,
    *,
    email: str | None = None,
    user_id: UUID | None = None,
    challenge: str | None = None,
) -> None:
    """Store a one-time code, hashed.

    Args:
        code_hash (str): The code after signin.codes.hash_code.
        kind (str): invite | reset | app.
        ttl_s (float): How many seconds it works.
        email (str | None): reset: the account. invite: the only address it may be used with, None for any.
        user_id (UUID | None): app: whose sign-in the code carries.
        challenge (str | None): app: the PKCE challenge, None for a QR code.
    """
    await _run(
        "insert into auth_codes (code_hash, kind, email, user_id, challenge, expires_at) "
        "values (%s, %s, %s, %s, %s, now() + make_interval(secs => %s))",
        (code_hash, kind, email, user_id, challenge, float(ttl_s)),
    )


async def find_code(code_hash: str, kind: str) -> dict | None:
    """Look at an unused, unexpired code without consuming it: the cheap check before a password is hashed.

    Args:
        code_hash (str): The code, hashed.
        kind (str): invite | reset.

    Returns:
        dict | None: One key, `email`: the address it is bound to, itself None for an invite anyone may use.
            None: the code is unknown, used or expired.
    """
    return await _one(
        "select email from auth_codes where code_hash = %s and kind = %s and used_at is null and expires_at > now()",
        (code_hash, kind),
    )


async def consume_code(code_hash: str, kind: str) -> dict | None:
    """Use a one-time code up. Invite and reset codes are consumed in accounts.py, inside their transaction.

    Args:
        code_hash (str): The code, hashed.
        kind (str): The kind it must be.

    Returns:
        dict | None: Its row (`email`, `user_id`, `challenge`) exactly once, None from then on and for a code that
            is unknown or expired.
    """
    return await _one(CONSUME_CODE, (code_hash, kind))


async def expire_app_codes(user_id: UUID) -> None:
    """Void the user's app codes not yet exchanged: signing out everywhere (rotate, a new password) ends them too.

    Args:
        user_id (UUID): Whose codes.
    """
    await _run(
        "update auth_codes set used_at = now() where kind = 'app' and user_id = %s and used_at is null", (user_id,)
    )
