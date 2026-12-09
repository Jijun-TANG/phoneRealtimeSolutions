"""Accounts: signing in (/v1/auth/*) and the account itself (/v1/me).

No SQL here (store.py) and no crypto (signin.py). Every refusal has one shape:
{"detail": "<one English sentence>", "code": "<machine code>"}. The one other body is the token
check's 401, unchanged: {"detail": "missing or invalid token"}. Request bodies are read and
checked by hand, so a bad one never gets FastAPI's list-shaped 422.

Never log emails, passwords, codes, nonces, tokens or ID tokens: one line per call, ids and
statuses. Never read request.client: behind the Rust relay every request comes from 127.0.0.1
and a caller can send any X-Forwarded-For, so the limits are per email and per user.
"""
from __future__ import annotations

import asyncio
import json
import logging
from datetime import datetime, timezone
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from fastapi.routing import APIRoute

from . import config, signin, store, users
from .users import User, current_user

log = logging.getLogger("relay.accounts")
MAX_BODY = 16 * 1024
# After an account is deleted its photo prefixes are emptied a second time. 150 s: the Rust relay
# goes on accepting the deleted account's token for up to 30 s (its cached row), and an ask
# accepted then, or already in flight, uploads its photo as late as 60 s + 30 s after it started.
# ponytail: a relay restart inside those 150 s leaves such photos, and app.purge does not find
# them because it walks session rows. A bucket-against-rows sweep in app.purge if that happens.
SWEEP_AFTER_S = 150.0
_sweeps: set[asyncio.Task] = set()  # the sweeps that wait: asyncio itself keeps no reference to a task


class Refused(Exception):
    """What an account route answers instead of a result: status, machine code, one sentence."""

    def __init__(self, status: int, code: str, detail: str, retry_after: int | None = None) -> None:
        super().__init__(code)
        self.status, self.code, self.detail, self.retry_after = status, code, detail, retry_after


class AccountRoute(APIRoute):
    """Every account route: a Refused becomes its JSON body, and the call gets its one log line."""

    def get_route_handler(self):
        inner, name = super().get_route_handler(), self.name

        async def handler(request: Request) -> Response:
            code = ""
            try:
                response = await inner(request)
            except Refused as refused:
                headers = {"Retry-After": str(refused.retry_after)} if refused.retry_after else None
                response = JSONResponse({"detail": refused.detail, "code": refused.code}, refused.status, headers)
                code = f" code={refused.code}"
            except HTTPException as denied:  # the token check's 401: its body stays what it always was
                log.info("auth route=%s status=%s user=%s", name, denied.status_code,
                         getattr(request.state, "user_id", "-"))
                raise
            response.headers["Cache-Control"] = "no-store"  # these replies carry tokens and account data
            log.info("auth route=%s status=%s user=%s%s", name, response.status_code,
                     getattr(request.state, "user_id", "-"), code)
            return response

        return handler


router = APIRouter(route_class=AccountRoute)

# ---------------------------------------------------------------------------------- bodies


async def _body(request: Request) -> bytes:
    """The request body, 16 KiB at most."""
    too_large = Refused(413, "too_large", "The request body is larger than 16 KiB.")
    try:
        if int(request.headers.get("content-length", "0")) > MAX_BODY:
            raise too_large  # known before a byte of it is read
    except ValueError:
        pass
    body = b""
    async for chunk in request.stream():
        body += chunk
        if len(body) > MAX_BODY:
            raise too_large
    return body


def _fields(request: Request, body: bytes, required: tuple[str, ...], optional: tuple[str, ...] = ()) -> dict:
    """The body as the route's text fields. An optional field that is missing or null is None.
    An empty body means {} and needs no Content-Type: the page posts nothing to the routes that
    read no field, and through the Rust relay such a request arrives without either header."""
    if body and request.headers.get("content-type", "").split(";")[0].strip().lower() != "application/json":
        raise Refused(415, "unsupported_media_type", "Send the request body as application/json.")
    wanted = ", ".join((*required, *(f"{name} (optional)" for name in optional)))
    invalid = Refused(422, "invalid_request", f"Send a JSON object with these text fields: {wanted}.")
    try:
        data = json.loads(body or b"{}")
    except (ValueError, RecursionError):
        raise invalid from None
    if not isinstance(data, dict):
        raise invalid
    fields = {}
    for name in (*required, *optional):
        value = data.get(name)
        if value is None and name in optional:
            fields[name] = None
            continue
        if not isinstance(value, str):
            raise invalid
        try:
            value.encode()
        except UnicodeEncodeError:  # a lone surrogate: no hash and no database takes it
            raise invalid from None
        fields[name] = value
    return fields


# --------------------------------------------------------------------------------- results


def _when(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def account_json(row: dict) -> dict:
    """The Account of the API, from store.account(). The password hash stays behind."""
    has = {"password": row["password_hash"], "passkey": row["passkeys"],
           "apple": "apple" in row["providers"], "google": "google" in row["providers"]}
    return {
        "id": str(row["id"]),
        "name": row["display_name"] or row["name"],
        "email": row["email"],
        "methods": [method for method, present in has.items() if present],
        "passkeys": [{"id": key["credential_id"], "name": key["name"], "created_at": _when(key["created_at"]),
                      "last_used_at": key["last_used_at"] and _when(key["last_used_at"])} for key in row["passkeys"]],
        "created_at": _when(row["created_at"]),
    }


def auth_result(row: dict, created: bool = False) -> dict:
    """The AuthResult of the API: the relay's signed token for this user, and the account."""
    return {"token": config.make_token(row["id"], row["token_version"]), "account": account_json(row),
            "created": created}


def _signed_in(request: Request, row: dict, *, created: bool = False, status: int = 200) -> JSONResponse:
    """The reply of every sign-in. A disabled account is told so here and only here: once the
    credentials have verified, so it says nothing to someone without them."""
    request.state.user_id = row["id"]
    # The token handed out below must work on the next request, whatever the token check still
    # remembers: app.account and app.pair change users behind this process's back.
    users.forget(row["id"])
    if row["revoked_at"] is not None:
        raise Refused(403, "account_disabled", "This account is disabled.")
    return JSONResponse(auth_result(row, created), status)


async def _account(user_id: UUID) -> dict:
    """The account of a user this request has authenticated. Deleted since: the token's 401."""
    row = await store.account(user_id=user_id)
    if row is None:
        raise HTTPException(status_code=401, detail="missing or invalid token")
    return row


async def _caller(request: Request, user: User = Depends(current_user)) -> User:
    request.state.user_id = user.id  # for the log line
    return user


# ------------------------------------------------------------------ passwords and guesses


def _busy() -> Refused:
    return Refused(429, "busy", "The relay is busy: try again in a moment.", 2)


def _weak_password() -> Refused:
    return Refused(422, "weak_password", "The password must have 8 to 128 characters and must not be the email.")


def _gate(key: str | None) -> None:
    """Before a password or a reset code is checked for `key`: a normalised email or a user id
    (None: an email that cannot exist, nothing to count). Whoever passes has one attempt counted
    until signin.unthrottle(key) says the secret was right."""
    if signin.hash_queue_full():
        raise _busy()
    wait = signin.throttled(key) if key else 0
    if wait:
        raise Refused(429, "too_many_attempts", "Too many failed attempts: try again later.", wait)


async def _hash(password: str) -> str:
    try:
        return await signin.hash_password(password)
    except signin.Busy:
        raise _busy() from None


async def _check(password: str, stored: str | None) -> bool:
    try:
        return await signin.check_password(signin.nfkc(password), stored)
    except signin.Busy:
        raise _busy() from None


async def check_current_password(user_id: UUID, stored: str, given: str | None) -> None:
    """The bearer token alone never adds, changes or removes a way to sign in: the routes that do
    ask for the current password too. Guesses are counted per user."""
    wrong = Refused(403, "wrong_password", "The current password is wrong.")
    if given is None:
        raise wrong
    _gate(str(user_id))
    if not await _check(given, stored):
        raise wrong
    signin.unthrottle(str(user_id))


def _invite_invalid() -> Refused:
    return Refused(403, "invite_invalid", "This invite code is not valid.")


def _usable_invite(code: dict | None, email: str | None) -> None:
    if code is None or code["email"] not in (None, email):  # an invite bound to an email only works for it
        raise _invite_invalid()


# --------------------------------------------------------------------------------- sign-in


@router.get("/v1/auth/config")
async def auth_config() -> dict:
    """What a sign-in screen can offer on this relay."""
    providers = ["email", "passkey", *(p for p in ("apple", "google") if signin.provider_audience(p))]
    return {"providers": providers, "google_client_id": config.GOOGLE_CLIENT_ID or None, "signup": "invite"}


@router.post("/v1/auth/challenge")
async def challenge(request: Request) -> dict:
    """The nonce of one Apple or Google sign-in. Stateless: issuing one stores nothing."""
    await _body(request)  # no field is read: whatever came is not looked at, only its size
    return {"nonce": signin.new_challenge("signin"), "expires_in": signin.CHALLENGE_TTL_S}


@router.post("/v1/auth/email/login")
async def email_login(request: Request) -> Response:
    fields = _fields(request, await _body(request), ("email", "password"))
    email = signin.clean_email(fields["email"])
    row = await store.account(email=email) if email else None
    _gate(email)
    # One hash whether the account exists or not, and one answer: nothing tells the two apart.
    if not await _check(fields["password"], row["password_hash"] if row else None):
        raise Refused(401, "invalid_credentials", "Wrong email or password.")
    signin.unthrottle(email)
    if row["revoked_at"] is None and signin.needs_rehash(row["password_hash"]):
        try:  # the stored hash is below today's cost, and this is the one moment the password is here
            fresh = await signin.hash_password(signin.nfkc(fields["password"]))
            await store.set_password(row["id"], row["password_hash"], fresh, bump=False)
        except signin.Busy:
            pass  # the next login does it
    return _signed_in(request, row)


@router.post("/v1/auth/email/signup")
async def email_signup(request: Request) -> Response:
    fields = _fields(request, await _body(request), ("email", "password", "name", "invite_code"))
    email = signin.clean_email(fields["email"])
    if email is None:
        raise Refused(422, "invalid_email", "This is not an email address.")
    password = signin.new_password(fields["password"], email)
    if password is None:
        raise _weak_password()
    name = signin.clean_name(fields["name"])
    if name is None:
        raise Refused(422, "invalid_name", "The name must have 1 to 80 characters.")
    # The invite is looked at before the password is hashed (a bad one costs nothing) and consumed
    # in the transaction that writes the account (a signup that fails does not burn it).
    invite = signin.hash_code(signin.normalize_code(fields["invite_code"]))
    _usable_invite(await store.find_code(invite, "invite"), email)
    made = await store.create_account(email=email, display_name=name, password_hash=await _hash(password),
                                      invite_hash=invite)
    if made == "invite":
        raise _invite_invalid()
    if made == "email":
        raise Refused(409, "email_in_use", "An account with this email already exists.")
    return _signed_in(request, await _account(made), created=True, status=201)


@router.post("/v1/auth/email/reset")
async def email_reset(request: Request) -> Response:
    fields = _fields(request, await _body(request), ("email", "code", "password"))
    email = signin.clean_email(fields["email"])
    password = signin.new_password(fields["password"], email)
    if password is None:
        raise _weak_password()
    if email is None:
        raise Refused(403, "code_invalid", "This reset code is not valid.")
    _gate(email)
    code_hash = signin.hash_code(signin.normalize_code(fields["code"]))
    code = await store.find_code(code_hash, "reset")  # a wrong code costs no hash
    if code is None or code["email"] != email:
        raise Refused(403, "code_invalid", "This reset code is not valid.")
    signin.unthrottle(email)
    done = await store.reset_password(code_hash, email, await _hash(password))
    if done == "code":
        raise Refused(403, "code_invalid", "This reset code is not valid.")
    if done == "disabled":
        raise Refused(403, "account_disabled", "This account is disabled.")
    users.forget(done)  # the version moved: the old tokens die now, the new one works now
    return _signed_in(request, await _account(done))


async def _provider_sign_in(request: Request, provider: str, token_field: str, optional: tuple[str, ...]) -> Response:
    brand = provider.title()
    if not signin.provider_audience(provider):
        raise Refused(404, "provider_disabled", f"Sign in with {brand} is not set up on this relay.")
    fields = _fields(request, await _body(request), (token_field, "nonce"), optional)
    try:
        identity = await signin.verify_id_token(provider, fields[token_field], fields["nonce"])
    except signin.TokenRefused as refused:
        detail = ("The sign-in nonce is not valid: ask for a new one and sign in again."
                  if refused.code == "nonce_invalid" else f"This {brand} identity token is not accepted.")
        raise Refused(401, refused.code, detail) from None
    except signin.ProviderUnavailable:
        raise Refused(503, "provider_unavailable", f"The keys of {brand} cannot be fetched right now: try again in a moment.") from None
    key, created = (provider, identity.subject), False
    row = await store.account(identity=key)
    if row is None:
        # A new account. Nothing is linked by email: an address that already has an account
        # signs in the way that account does.
        in_use = Refused(409, "email_in_use", "An account with this email already exists: sign in with your password.")
        if identity.email and await store.account(email=identity.email):
            raise in_use
        if fields["invite_code"] is None:
            raise Refused(403, "invite_required", "A new account needs an invite code.")
        invite = signin.hash_code(signin.normalize_code(fields["invite_code"]))
        _usable_invite(await store.find_code(invite, "invite"), identity.email)
        name = identity.name or signin.clean_name(fields.get("name") or "")  # Apple hands the name to the app, once
        made = await store.create_account(email=identity.email, display_name=name, password_hash=None,
                                          invite_hash=invite, identity=key)
        if made == "invite":
            raise _invite_invalid()
        if made == "email":
            raise in_use
        created = made != "identity"  # 'identity': it signed up on another device a moment ago
        row = await _account(made) if created else await store.account(identity=key)
    return _signed_in(request, row, created=created)


@router.post("/v1/auth/apple")
async def apple(request: Request) -> Response:
    return await _provider_sign_in(request, "apple", "identity_token", ("name", "invite_code"))


@router.post("/v1/auth/google")
async def google(request: Request) -> Response:
    return await _provider_sign_in(request, "google", "id_token", ("invite_code",))


# ----------------------------------------------------------------------------- the account


@router.get("/v1/me")
async def me(user: User = Depends(_caller)) -> dict:
    return account_json(await _account(user.id))


@router.patch("/v1/me")
async def rename(request: Request, user: User = Depends(_caller)) -> dict:
    fields = _fields(request, await _body(request), ("name",))
    name = signin.clean_name(fields["name"])
    if name is None:
        raise Refused(422, "invalid_name", "The name must have 1 to 80 characters.")
    await store.rename_account(user.id, name)
    return account_json(await _account(user.id))


@router.post("/v1/me/password")
async def change_password(request: Request, user: User = Depends(_caller)) -> Response:
    fields = _fields(request, await _body(request), ("current_password", "new_password"))
    row = await _account(user.id)
    password = signin.new_password(fields["new_password"], row["email"])
    if password is None:
        raise _weak_password()
    if row["password_hash"] is None:
        raise Refused(409, "no_password", "This account has no password: set one with a reset code.")
    await check_current_password(user.id, row["password_hash"], fields["current_password"])
    # Only over the hash that was just checked: a reset that lands in between wins.
    if not await store.set_password(user.id, row["password_hash"], await _hash(password), bump=True):
        raise Refused(403, "wrong_password", "The current password is wrong.")
    users.forget(user.id)  # every other device and the web page are signed out; this reply carries the new token
    return _signed_in(request, await _account(user.id))


@router.post("/v1/me/tokens/rotate")
async def rotate(request: Request, user: User = Depends(_caller)) -> Response:
    """Sign out everywhere: every token of the user dies, the reply carries the new one."""
    await _body(request)
    await store.bump_token_version(user.id)
    users.forget(user.id)
    return _signed_in(request, await _account(user.id))


async def _delete_photos(sessions: list[UUID]) -> None:
    try:
        await store.delete_photos(sessions)
    except Exception:  # the rows are gone either way: the account is deleted, say so
        log.exception("account delete: photos not deleted")


async def _sweep_later(sessions: list[UUID]) -> None:
    """An ask already in flight on the Rust relay may upload its photo after the account is gone."""
    await asyncio.sleep(SWEEP_AFTER_S)
    await _delete_photos(sessions)


@router.post("/v1/me/delete")
async def delete(request: Request, user: User = Depends(_caller)) -> Response:
    fields = _fields(request, await _body(request), (), ("current_password",))
    row = await _account(user.id)
    if row["password_hash"] is not None:
        await check_current_password(user.id, row["password_hash"], fields["current_password"])
    sessions = await store.delete_user(user.id)  # the row first: from here on no token and no new session
    users.forget(user.id)
    await _delete_photos(sessions)
    # ponytail: photos that neither sweep could delete (the photo store down all that time) stay
    # behind with no row pointing at them. A bucket-against-rows sweep in app.purge if that happens.
    if sessions:
        # A task of its own, not the response's background task: uvicorn waits for those on Ctrl-C
        # (measured: the relay would not stop for up to 150 s after a deletion).
        sweep = asyncio.create_task(_sweep_later(sessions))
        _sweeps.add(sweep)
        sweep.add_done_callback(_sweeps.discard)
    return Response(status_code=204)
