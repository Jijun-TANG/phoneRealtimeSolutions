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

    The commands `invite` and `reset` of `app/account.py` come here through `_new_code`, and the route `app_code` comes
    directly. The code itself is shown only after this, so it works from the moment somebody can read it. The command
    line and the relay are two processes that never talk to each other: the table `auth_codes` is where they meet. Later
    `consume_code` uses an app code up, `create_account` an invite and `reset_password` a reset code.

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


async def insert_app_code(code_hash: str, ttl_s: float, user_id: UUID, version: int, challenge: str | None) -> bool:
    """Store an app code, only while the token it was asked with is still the user's current one.

    The user's row is locked for the insert (`for share`). A reset or a sign-out everywhere that moves the version waits
    for it, and its expire_app_codes() then finds this code too. One that moved the version first leaves nothing to
    insert: without this, a stolen token could ask for a code at the moment of a reset and keep the account.

    The route `app_code` of the Python relay calls it with the version that `current_user` read along with the token,
    and answers 401 when nothing was stored. The code then waits in `auth_codes` until `exchange` spends it through
    `consume_code`, once, when the phone or the app's sign-in sheet sends it back.

    Args:
        code_hash (str): The code after signin.codes.hash_code.
        ttl_s (float): How many seconds it works.
        user_id (UUID): Whose sign-in the code carries.
        version (int): The token_version of the token that asks.
        challenge (str | None): The PKCE challenge, None for a QR code.

    Returns:
        bool: False when the version has moved: nothing was stored.
    """
    row = await _one(
        "insert into auth_codes (code_hash, kind, user_id, challenge, expires_at) "
        "select %s, 'app', id, %s, now() + make_interval(secs => %s) from users "
        "where id = %s and token_version = %s for share returning user_id",
        (code_hash, challenge, float(ttl_s), user_id, version),
    )
    return row is not None


async def find_code(code_hash: str, kind: str) -> dict | None:
    """Look at an unused, unexpired code without consuming it: the cheap check before a password is hashed.

    `_invite_for` looks here for the invite of a new account, by email, Apple, Google or Supabase, when the relay wants
    one, and `email_reset` for a reset code. Nothing is reserved by it: another request can use the code up in the very
    next moment. That is why `create_account` and `reset_password` ask again with `CONSUME_CODE`, in the same
    transaction that writes the account or the password.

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

    `exchange` calls this first, when the app brings the code from a QR code or from its web sign-in. If two phones
    bring the same code at the same moment, Postgres lets one statement change the row in `auth_codes`, and the other
    one finds it used. The code is spent even when `pkce_ok` then refuses the verifier, so nobody gets a second guess.
    With the `user_id` of the row `exchange` loads the account, and `signed_in` hands out the token.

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

    `change_password`, `rotate`, `email_reset`, and `_identity_sign_in` after the link of a mail, call this once they
    have raised `token_version` and called `forget`. A stored app code does not carry that version: one that still
    stands on a screen as a QR code would otherwise let a phone in after everybody was signed out. `insert_app_code`
    covers the moment in between, so a code written beside a reset does not survive it. The rows are only marked as
    used, and `delete_expired_codes` clears them away later. When an account is deleted nobody has to call this, because
    its app codes go with the row of the user.

    Args:
        user_id (UUID): Whose codes.
    """
    await _run(
        "update auth_codes set used_at = now() where kind = 'app' and user_id = %s and used_at is null", (user_id,)
    )
