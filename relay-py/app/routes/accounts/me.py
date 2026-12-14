"""The account itself: /v1/me. Its name, password and tokens, its passkeys and app codes, and its deletion."""

from __future__ import annotations

import asyncio
import logging
from urllib.parse import quote, urlencode
from uuid import UUID

import qrcode
import qrcode.image.svg
from fastapi import APIRouter, Depends, Request
from fastapi.responses import JSONResponse, Response

from ... import photos, signin, store, users
from ...background import spawn
from ...users import User
from . import common

router = APIRouter(route_class=common.AccountRoute)
log = logging.getLogger("relay.accounts")
# After an account is deleted its photo prefixes are emptied a second time. 150 s: the Rust relay
# goes on accepting the deleted account's token for up to 30 s (its cached row), and an ask
# accepted then, or already in flight, uploads its photo as late as 60 s + 30 s + 4 s after it started
# (the model, then photos.STORE_LIMIT_S and what boto3 takes to give up).
# ponytail: a relay restart inside those 150 s leaves such photos, and app.purge does not find
# them because it walks session rows. A bucket-against-rows sweep in app.purge if that happens.
SWEEP_AFTER_S = 150.0


# ----------------------------------------------------------------------------- the account


@router.get("/v1/me")
async def me(user: User = Depends(common.caller)) -> dict:
    """Show the caller's account.

    Args:
        user (User): The caller.

    Returns:
        dict: The Account.
    """
    return common.account_json(await common.load_account(user.id))


@router.patch("/v1/me")
async def rename(request: Request, user: User = Depends(common.caller)) -> dict:
    """Change the display name of the account.

    Args:
        request (Request): The body holds `name`.
        user (User): The caller.

    Returns:
        dict: The Account, with the new name.

    Raises:
        Refused: 422 `invalid_name`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("name",))
    name = signin.validation.clean_name(fields["name"])
    if name is None:
        raise common.Refused(422, "invalid_name", "The name must have 1 to 80 characters.")
    await store.accounts.rename_account(user.id, name)
    return common.account_json(await common.load_account(user.id))


@router.post("/v1/me/password")
async def change_password(request: Request, user: User = Depends(common.caller)) -> Response:
    """Change the password, and sign every other device out.

    Args:
        request (Request): The body holds `current_password` and `new_password`.
        user (User): The caller.

    Returns:
        Response: 200 with an AuthResult: the only token that still works.

    Raises:
        Refused: 422 `weak_password`, 409 `no_password`, 403 `wrong_password`, 429 `too_many_attempts` or `busy`,
            403 `account_disabled` for an account disabled less than users.USER_CACHE_S ago.
    """
    fields = common.read_fields(request, await common.read_body(request), ("current_password", "new_password"))
    row = await common.load_account(user.id)
    password = signin.validation.new_password(fields["new_password"], row["email"])
    if password is None:
        raise common.weak_password()
    if row["password_hash"] is None:
        raise common.Refused(409, "no_password", "This account has no password: set one with a reset code.")
    await common.check_current_password(user.id, row["password_hash"], fields["current_password"])
    # Only over the hash that was just checked: a reset that lands in between wins.
    if not await store.accounts.set_password(
        user.id, row["password_hash"], await common.hash_password(password), bump=True
    ):
        raise common.Refused(403, "wrong_password", "The current password is wrong.")
    users.forget(user.id)  # every other device and the web page are signed out; this reply carries the new token
    await store.codes.expire_app_codes(user.id)
    return common.signed_in(request, await common.load_account(user.id))


@router.post("/v1/me/tokens/rotate")
async def rotate(request: Request, user: User = Depends(common.caller)) -> Response:
    """Sign out everywhere: every token of the user dies, the reply carries the new one.

    At once on this relay. The Rust relay keeps a user's row for 30 s, and may take an old token until then.

    Args:
        request (Request): No field of its body is read.
        user (User): The caller.

    Returns:
        Response: 200 with the AuthResult.

    Raises:
        Refused: 403 `account_disabled` for an account disabled less than users.USER_CACHE_S ago.
    """
    await common.read_body(request)
    await store.accounts.bump_token_version(user.id)
    users.forget(user.id)
    await store.codes.expire_app_codes(user.id)  # a QR code still on some screen is a sign-in too
    return common.signed_in(request, await common.load_account(user.id))


async def _delete_photos(sessions: list[UUID]) -> None:
    """Delete the photos of sessions that are gone. Never raises.

    Args:
        sessions (list[UUID]): The ids delete_user() returned.
    """
    try:
        await photos.delete_photos(sessions)
    except Exception:  # the rows are gone either way: the account is deleted, say so
        log.exception("account delete: photos not deleted")


async def _sweep_later(sessions: list[UUID]) -> None:
    """Delete the same photos once more, after SWEEP_AFTER_S.

    An ask already in flight on the Rust relay may upload its photo after the account is gone.

    Args:
        sessions (list[UUID]): The sessions of the deleted account.
    """
    await asyncio.sleep(SWEEP_AFTER_S)
    await _delete_photos(sessions)


@router.post("/v1/me/delete")
async def delete(request: Request, user: User = Depends(common.caller)) -> Response:
    """Delete the account with all it holds: sessions, questions, photos, passkeys.

    Args:
        request (Request): The body holds `current_password` when the account has a password. Without one, the
            token is enough.
        user (User): The caller.

    Returns:
        Response: 204, no body.

    Raises:
        Refused: 403 `wrong_password`, 429 `too_many_attempts` or `busy`.
    """
    fields = common.read_fields(request, await common.read_body(request), (), ("current_password",))
    row = await common.load_account(user.id)
    if row["password_hash"] is not None:
        await common.check_current_password(user.id, row["password_hash"], fields["current_password"])
    sessions = await store.accounts.delete_user(user.id)  # the row first: from here on no token and no new session
    users.forget(user.id)
    await _delete_photos(sessions)
    # ponytail: photos that neither sweep could delete (the photo store down all that time) stay
    # behind with no row pointing at them. A bucket-against-rows sweep in app.purge if that happens.
    if sessions:
        # A task of its own, not the response's background task: uvicorn waits for those on Ctrl-C
        # (measured: the relay would not stop for up to 150 s after a deletion).
        spawn(_sweep_later(sessions))
    return Response(status_code=204)


# ----------------------------------------------------------- the account's passkeys and codes


@router.post("/v1/me/passkeys/options")
async def new_passkey_options(request: Request, user: User = Depends(common.caller)) -> dict:
    """Give the page what navigator.credentials.create() needs to add a passkey.

    The bearer token alone never adds a way to sign in: the challenge that lets a passkey in is only
    made for the current password.

    Args:
        request (Request): The body holds `current_password`. Its Origin is read too.
        user (User): The caller.

    Returns:
        dict: The challenge, the relay, the user, the accepted algorithms and the passkeys already there.

    Raises:
        Refused: 403 `origin_not_allowed` or `wrong_password`, 409 `no_password` or `too_many_passkeys`,
            429 `too_many_attempts` or `busy`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("current_password",))
    rp_id = common.passkey_host(request)
    row = await common.load_account(user.id)
    if row["password_hash"] is None:
        raise common.Refused(
            409, "no_password", "This account has no password: set one with a reset code, then add a passkey."
        )
    await common.check_current_password(user.id, row["password_hash"], fields["current_password"])
    if len(row["passkeys"]) >= signin.passkeys.MAX_PASSKEYS:
        raise _too_many_passkeys()
    return {
        "challenge": signin.challenges.new_challenge(f"register:{user.id.hex}"),
        "rp": {"id": rp_id, "name": "AskRelay"},
        "user": {
            "id": signin.passkeys.user_handle(user.id),
            "name": row["email"] or row["name"],
            "display_name": row["display_name"] or row["name"],
        },
        "pub_key_cred_params": [
            {"type": "public-key", "alg": signin.passkeys.ES256},
            {"type": "public-key", "alg": signin.passkeys.RS256},
        ],
        "exclude_credentials": [key["credential_id"] for key in row["passkeys"]],
        "timeout_ms": signin.passkeys.PASSKEY_TIMEOUT_MS,
    }


def _too_many_passkeys() -> common.Refused:
    """Make the refusal for an account that holds MAX_PASSKEYS already.

    Returns:
        common.Refused: 409 `too_many_passkeys`, to raise.
    """
    return common.Refused(
        409, "too_many_passkeys", f"This account already has {signin.passkeys.MAX_PASSKEYS} passkeys: remove one first."
    )


@router.post("/v1/me/passkeys")
async def add_passkey(request: Request, user: User = Depends(common.caller)) -> Response:
    """Store the passkey a browser has just made.

    Args:
        request (Request): The body holds its `name`, and what navigator.credentials.create() returned.
        user (User): The caller, for whom new_passkey_options() made the challenge.

    Returns:
        Response: 201 with the Account.

    Raises:
        Refused: 422 `invalid_name`, 403 `origin_not_allowed`, 401 `passkey_invalid`, 409 `too_many_passkeys` or
            `passkey_exists`.
    """
    fields = common.read_fields(
        request,
        await common.read_body(request),
        ("name", "id", "client_data_json", "authenticator_data", "public_key"),
        integers=("public_key_alg",),
    )
    name = signin.validation.clean_name(fields["name"])
    if name is None:
        raise common.Refused(422, "invalid_name", "The name must have 1 to 80 characters.")
    common.passkey_host(request)
    try:
        made = signin.passkeys.new_passkey(
            user.id,
            fields["id"],
            fields["client_data_json"],
            fields["authenticator_data"],
            fields["public_key"],
            fields["public_key_alg"],
        )
    except signin.passkeys.PasskeyRefused:
        raise common.passkey_invalid() from None
    if (
        len((await common.load_account(user.id))["passkeys"]) >= signin.passkeys.MAX_PASSKEYS
    ):  # said before the challenge is spent
        raise _too_many_passkeys()
    if not signin.challenges.spend_challenge(made.challenge, f"register:{user.id.hex}"):
        raise common.passkey_invalid()
    added = await store.passkeys.insert_passkey(
        user.id,
        fields["id"],
        made.rp_id,
        made.public_key,
        made.alg,
        made.sign_count,
        name,
        signin.passkeys.MAX_PASSKEYS,
    )
    if added == "too_many":
        raise _too_many_passkeys()
    if added == "exists":
        raise common.Refused(409, "passkey_exists", "This passkey is already registered.")
    return JSONResponse(common.account_json(await common.load_account(user.id)), 201)


@router.delete("/v1/me/passkeys/{credential_id}")
async def remove_passkey(credential_id: str, user: User = Depends(common.caller)) -> dict:
    """Remove a passkey from the account. The token is enough, no password is asked.

    Args:
        credential_id (str): The passkey's id, as the Account lists it.
        user (User): The caller.

    Returns:
        dict: The Account without it.

    Raises:
        Refused: 404 `not_found`.
    """
    if not await store.passkeys.delete_passkey(user.id, credential_id):
        raise common.Refused(404, "not_found", "This account has no such passkey.")
    return common.account_json(await common.load_account(user.id))


def _qr_svg(link: str) -> str:
    """Draw a link as a QR code. Runs on a thread: it blocks.

    Args:
        link (str): What the phone's camera will read.

    Returns:
        str: An SVG, for the page to show.
    """
    return qrcode.make(link, image_factory=qrcode.image.svg.SvgPathImage, border=2).to_string().decode()


@router.post("/v1/me/app-code")
async def app_code(request: Request, user: User = Depends(common.caller)) -> Response:
    """Make a one-time code that signs the app in as this user.

    With a PKCE challenge: for the app's web sign-in sheet, which alone knows the verifier. Without: for
    the QR code the page shows.

    Args:
        request (Request): The body may hold `challenge`.
        user (User): The caller.

    Returns:
        Response: 201 with `code`, and `expires_in` in seconds. Without a challenge, `link` and `qr_svg` too.

    Raises:
        Refused: 422 `invalid_request` for something that is not a PKCE challenge.
    """
    fields = common.read_fields(request, await common.read_body(request), (), ("challenge",))
    challenge = fields["challenge"]
    if challenge is not None and not signin.codes.pkce_challenge_ok(challenge):
        raise common.Refused(
            422, "invalid_request", "The challenge must be a PKCE S256 challenge: 43 base64url characters."
        )
    code = signin.codes.new_app_code()
    ttl = signin.codes.APP_CODE_PKCE_TTL_S if challenge else signin.codes.APP_CODE_TTL_S
    await store.codes.insert_code(signin.codes.hash_code(code), "app", ttl, user_id=user.id, challenge=challenge)
    reply = {"code": code, "expires_in": ttl}
    if challenge is None:
        # Built the way app.pair builds its link, from PUBLIC_URL: the address the phone must use.
        reply["link"] = "askrelay://account?" + urlencode(
            {"url": signin.passkeys.public_origin(), "code": code}, quote_via=quote
        )
        reply["qr_svg"] = await asyncio.to_thread(_qr_svg, reply["link"])
    return JSONResponse(reply, 201)
