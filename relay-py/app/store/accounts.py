"""Users: the row every token belongs to, and the account (email, password, identities) on top of it."""

from __future__ import annotations

from uuid import UUID, uuid4

import psycopg

from . import db
from .codes import CONSUME_CODE
from .db import _all, _one, _run

_ACCOUNT_COLUMNS = (
    "u.id, u.name, u.email, u.display_name, u.password_hash, u.token_version, u.revoked_at, u.created_at, "
    "array(select i.provider from identities i where i.user_id = u.id) as providers"
)


async def get_user(user_id: UUID) -> dict | None:
    """Read what the token check needs to know about a user.

    `_user_row` and `_recheck` in `users.py` read the row here, and only when the remembered copy is missing, 30 seconds
    old, or has just refused a token. This one statement is all that the token check of this relay ever asks; the Rust
    relay reads the same columns with a query of its own (`store::user` in `relay-rs/src/store.rs`).

    Args:
        user_id (UUID): The id a token claims, not yet verified.

    Returns:
        dict | None: `id`, `name`, `token_version` and `revoked_at`. None: no such user.
    """
    return await _one("select id, name, token_version, revoked_at from users where id = %s", (user_id,))


async def upsert_user(name: str) -> dict:
    """Create a user without an account, or take the one with this name. For app.pair.

    A disabled user is enabled again. The token version of an existing user stays, and so do the tokens signed with it.

    Only `main` of `app.pair` calls it in service. `auth` in `in_process.py` and `auth_headers` in the account tests
    call it too, to make a user with a token and nothing else.

    Args:
        name (str): `users.name`, unique, and what the relays log.

    Returns:
        dict: `id`, `name` and `token_version`: what its token is made of.
    """
    return await _one(
        "insert into users (name) values (%s) "
        "on conflict (name) do update set revoked_at = null "
        "returning id, name, token_version",
        (name,),
    )


async def revoke_user(name: str) -> dict | None:
    """Invalidate every token of this user by bumping the version that is signed into it.

    A relay that runs meanwhile accepts the old ones until it reads the user's row again, 30 s at most.

    In service only `main` of `app.pair` calls this, for `--revoke`, from a process of its own beside the relays. The
    next pairing of the same name, through `upsert_user`, prints a token signed with the new version.

    Args:
        name (str): `users.name`.

    Returns:
        dict | None: `id`, `name` and the new `token_version`. None: no user has this name.
    """
    return await _one(
        "update users set token_version = token_version + 1 where name = %s returning id, name, token_version",
        (name,),
    )


async def account(
    *, user_id: UUID | None = None, email: str | None = None, identity: tuple[str, str] | None = None
) -> dict | None:
    """Read a user as the account routes need it: the row, its providers and its passkeys.

    It holds the password hash: never pass it on. The caller gives one of the three arguments.

    The routes call it by email for a login, by identity for Apple, Google and Supabase, and by id through
    `load_account` once a token or a code has named the user; `app.account reset` calls it by email. One connection
    serves both statements, the user and the passkeys, and is back in the pool before the caller goes on. The row is
    never cached: what a route decides on is what the table says now.

    Args:
        user_id (UUID | None): Find the user by id.
        email (str | None): Or by email, normalised.
        identity (tuple[str, str] | None): Or by (provider, subject).

    Returns:
        dict | None: The columns of `_ACCOUNT_COLUMNS`, and `passkeys` as rows, oldest first. None: no such user.
    """
    if identity is not None:
        where, params = "u.id = (select user_id from identities where provider = %s and subject = %s)", identity
    elif email is not None:
        where, params = "u.email = %s", (email,)
    else:
        where, params = "u.id = %s", (user_id,)
    async with db.pool.connection() as conn:
        cur = await conn.execute(f"select {_ACCOUNT_COLUMNS} from users u where {where}", params)
        row = await cur.fetchone()
        if row is not None:
            cur = await conn.execute(
                "select credential_id, name, created_at, last_used_at from passkeys where user_id = %s "
                "order by created_at, credential_id",
                (row["id"],),
            )
            row["passkeys"] = await cur.fetchall()
    return row


async def list_users() -> list[dict]:
    """Read every user, oldest first: accounts and the users made by app.pair. For the command line.

    Only `list_accounts` of `app.account` calls this. It is one query for every user, the passkeys counted inside it, so
    even a long list costs one round trip.

    Returns:
        list[dict]: The columns of `_ACCOUNT_COLUMNS`, password hash included. `passkeys` is their number here.
    """
    return await _all(
        f"select {_ACCOUNT_COLUMNS}, (select count(*) from passkeys p where p.user_id = u.id) as passkeys "
        "from users u order by u.created_at, u.name"
    )


async def create_account(
    *,
    email: str | None,
    display_name: str | None,
    password_hash: str | None,
    invite_hash: str | None,
    identity: tuple[str, str] | None = None,
) -> UUID | str:
    """Write a new account, and use up the invite it was made with, if there is one.

    One transaction: the invite is consumed and the account written, or neither, so a signup that fails does not
    burn the invite.

    `email_signup` and `_identity_sign_in` call this last, after `_invite_for` has looked at the code and, for a
    password, after the hash. The code is consumed with `CONSUME_CODE` inside the transaction, so of two sign-ups that
    both passed `_invite_for` with one code, one gets 'invite' back. The insert of the identity catches the same person
    signing up on two devices at once, which the route turns into a plain sign-in.

    Args:
        email (str | None): Normalised. None: an Apple or Google sign-in without a verified address.
        display_name (str | None): The name to show. None: the provider gave none.
        password_hash (str | None): None: the account signs in with Apple or Google.
        invite_hash (str | None): The invite code, hashed. None: this account needs none.
        identity (tuple[str, str] | None): The (provider, subject) of that sign-in.

    Returns:
        UUID | str: The new user's id, or what refused it: 'invite' (used, expired, or bound to another email),
            'email' (in use), 'identity' (it has an account).
    """
    user_id, refused = uuid4(), ""
    async with db.pool.connection() as conn:
        async with conn.transaction():
            if invite_hash is not None:
                code = await (await conn.execute(CONSUME_CODE, (invite_hash, "invite"))).fetchone()
                if code is None or code["email"] not in (None, email):
                    refused = "invite"
            # users.name is what both relays log, so never the email. ponytail: 8 hex of the id;
            # two accounts sharing them is a unique violation (a 500, nothing written): retry with
            # a new id if a relay ever holds enough accounts to see one.
            # "on conflict do nothing", here and below: no unique-violation text with an email in the logs.
            if not refused:
                cur = await conn.execute(
                    "insert into users (id, name, email, display_name, password_hash) values (%s, %s, %s, %s, %s) "
                    "on conflict (email) where email is not null do nothing returning id",
                    (user_id, f"acct-{user_id.hex[:8]}", email, display_name, password_hash),
                )
                refused = "" if await cur.fetchone() else "email"
            if not refused and identity is not None:
                cur = await conn.execute(
                    "insert into identities (provider, subject, user_id) values (%s, %s, %s) "
                    "on conflict do nothing returning user_id",
                    (*identity, user_id),
                )
                refused = "" if await cur.fetchone() else "identity"
            if refused:
                raise psycopg.Rollback
    return refused or user_id


async def reset_password(code_hash: str, email: str, password_hash: str) -> UUID | str:
    """Set a new password for a reset code.

    One transaction: the reset code is consumed, the password set, and every token, every passkey and every other
    reset code of this email dies, or nothing changes.

    Only `email_reset` calls this, after `find_code` found the code and the new password is hashed. The code is consumed
    in the same transaction with `CONSUME_CODE`, so two resets with one code at the same moment end in one new password.
    The route then calls `users.forget` and `expire_app_codes`.

    Args:
        code_hash (str): The reset code, hashed.
        email (str): Normalised. The code must have been made for it.
        password_hash (str): The new password, hashed.

    Returns:
        UUID | str: The user's id, or what refused it: 'code' (used, expired, for another email, or the account is
            gone), 'disabled'.
    """
    refused, user = "", None
    async with db.pool.connection() as conn:
        async with conn.transaction():
            code = await (await conn.execute(CONSUME_CODE, (code_hash, "reset"))).fetchone()
            if code is not None and code["email"] == email:
                user = await (
                    await conn.execute(
                        "update users set password_hash = %s, token_version = token_version + 1 where email = %s "
                        "returning id, revoked_at",
                        (password_hash, email),
                    )
                ).fetchone()
            if user is None:
                refused = "code"
            elif user["revoked_at"] is not None:
                refused = "disabled"
            else:
                await conn.execute(
                    "update auth_codes set used_at = now() where kind = 'reset' and email = %s and used_at is null",
                    (email,),
                )
                # A passkey was let in by the password that is being replaced. Whoever knew that
                # password (someone who made the account under another person's address, or read
                # the password on the way) must not keep a way in after the owner's reset.
                await conn.execute("delete from passkeys where user_id = %s", (user["id"],))
            if refused:
                raise psycopg.Rollback
    return refused or user["id"]


async def set_password(user_id: UUID, old_hash: str, new_hash: str, *, bump: bool) -> bool:
    """Replace a password hash, only if it still is the one that was just checked.

    `change_password` calls this with `bump=True` after it has checked the current password, and `email_login` with
    `bump=False` to store a stronger hash of the same password. The old hash is part of the condition: a reset or
    another change that landed in the meantime makes this write nothing, and `change_password` then answers
    `wrong_password`.

    Args:
        user_id (UUID): Whose password.
        old_hash (str): The hash the current password was checked against.
        new_hash (str): What takes its place.
        bump (bool): True: every token of the user dies with the old password. False: the same password, hashed anew.

    Returns:
        bool: False when the stored hash is another one by now, or the user is gone: nothing was written.
    """
    row = await _one(
        "update users set password_hash = %s, token_version = token_version + %s "
        "where id = %s and password_hash = %s returning id",
        (new_hash, int(bump), user_id, old_hash),
    )
    return row is not None


async def bump_token_version(user_id: UUID, version: int | None = None) -> bool:
    """Make every token of this user invalid. users.forget(user_id) makes that true at once on this relay.

    `rotate` calls this with the version of the token that asks, so an old token taken before a reset gets no new one,
    and `_identity_sign_in` without, after a session at the Supabase project that began with the link of a mail. One
    statement checks and raises the version, so two sign-outs at the same moment move it once and only one of them gets
    True. `revoke_user`, `set_password`, `reset_password` and `set_disabled` move the same column in statements of their
    own.

    Args:
        user_id (UUID): Whose tokens.
        version (int | None): Only if this is still the current version, the one of the token that asks. None: whatever
            it is.

    Returns:
        bool: False when nothing was changed: the version had moved, or the user is gone.
    """
    row = await _one(
        "update users set token_version = token_version + 1 where id = %s and token_version = coalesce(%s, token_version) "
        "returning id",
        (user_id, version),
    )
    return row is not None


async def rename_account(user_id: UUID, display_name: str) -> None:
    """Change the name an account shows. `users.name`, the one in the logs, stays.

    Only `rename` calls this, and then reads the account again for its reply. Nothing here touches the token or the row
    that the token check keeps.

    Args:
        user_id (UUID): Whose name.
        display_name (str): The new one, already checked by clean_name.
    """
    await _run("update users set display_name = %s where id = %s", (display_name, user_id))


async def set_disabled(email: str | None, name: str, disabled: bool) -> dict | None:
    """Disable a user (sign-in refused, every token dead), or enable it again. Its old tokens stay dead.

    The email is tried first, then the name. A relay that runs meanwhile accepts the old tokens until it reads the
    user's row again, 30 s at most.

    In service only `set_disabled` of `app.account` calls this, for `disable` and `enable`; tests call it through `run`,
    behind the routes' back. One statement finds the user and changes the row, so nothing can come in between.

    Args:
        email (str | None): Normalised. None: what was typed is not an email.
        name (str): What was typed, taken as `users.name`.
        disabled (bool): True to disable, False to enable.

    Returns:
        dict | None: `id`, `name` and `email` of the user. None: there is no such user.
    """
    return await _one(
        "update users set revoked_at = case when %(off)s then now() end, "
        "  token_version = token_version + %(off)s::int "
        "where id = coalesce((select id from users where email = %(email)s), (select id from users where name = %(name)s)) "
        "returning id, name, email",
        {"off": disabled, "email": email, "name": name},
    )


async def delete_user(user_id: UUID) -> list[UUID]:
    """Delete a user. What hangs on the row goes with it.

    That is sessions, asks, llm_calls, questions, attempts, identities, passkeys and app codes. The photos stay in
    S3 until photos.delete_photos.

    Only `delete` calls this, after the current password has passed. The sessions it returns go to `_delete_photos` at
    once and to `_sweep_later` 150 seconds later, since the photos lie in the photo store, which no transaction of the
    database reaches.

    Args:
        user_id (UUID): Who goes.

    Returns:
        list[UUID]: The ids of the user's sessions, by which the photos are found.
    """
    async with db.pool.connection() as conn, conn.transaction():
        # The row lock: no session of this user can be created between the list and the delete.
        await conn.execute("select 1 from users where id = %s for update", (user_id,))
        cur = await conn.execute("select id from sessions where user_id = %s", (user_id,))
        sessions = [row["id"] for row in await cur.fetchall()]
        # Reset codes hang on the email, not on the row: one that outlived the account would
        # open the next account made with the same address.
        await conn.execute(
            "delete from auth_codes where kind = 'reset' and email = (select email from users where id = %s)",
            (user_id,),
        )
        await conn.execute("delete from users where id = %s", (user_id,))
    return sessions
