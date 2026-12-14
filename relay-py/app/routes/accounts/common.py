"""What every account route shares: the refusals, the bodies, the replies, the checks of a password or an address.

No SQL here (store/) and no crypto (signin/). Every refusal has one shape:
{"detail": "<one English sentence>", "code": "<machine code>"}. The one other body is the token
check's 401, unchanged: {"detail": "missing or invalid token"}. Request bodies are read and
checked by hand, so a bad one never gets FastAPI's list-shaped 422. The `Raises:` of a route lists its
own refusals. A bad body adds 413, 415 and 422 `invalid_request`: see read_body() and read_fields().

Never log emails, passwords, codes, nonces, tokens or ID tokens: one line per call, ids and
statuses. Never read request.client: behind the Rust relay every request comes from 127.0.0.1
and a caller can send any X-Forwarded-For, so the limits are per email and per user.
"""

from __future__ import annotations

import json
import logging
from collections.abc import Callable, Coroutine
from datetime import datetime, timezone
from typing import Any
from uuid import UUID

from fastapi import Depends, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from fastapi.routing import APIRoute

from ... import config, signin, store, users
from ...users import User, current_user

log = logging.getLogger("relay.accounts")
MAX_BODY = 16 * 1024


class Refused(Exception):
    """What an account route answers instead of a result: status, machine code, one sentence."""

    def __init__(self, status: int, code: str, detail: str, retry_after: int | None = None) -> None:
        """Hold the refusal until AccountRoute writes it.

        Args:
            status (int): The HTTP status.
            code (str): The machine code, one of BUILD_PLAN §6.5.
            detail (str): One English sentence for a person.
            retry_after (int | None): Seconds to wait, for the Retry-After header.
        """
        super().__init__(code)
        self.status, self.code, self.detail, self.retry_after = status, code, detail, retry_after


class AccountRoute(APIRoute):
    """Every account route: a Refused becomes its JSON body, and the call gets its one log line."""

    def get_route_handler(self) -> Callable[[Request], Coroutine[Any, Any, Response]]:
        """Wrap FastAPI's handler of this route.

        Returns:
            Callable[[Request], Coroutine[Any, Any, Response]]: The handler the router calls.
        """
        inner, name = super().get_route_handler(), self.name

        async def handler(request: Request) -> Response:
            """Answer one request, and log it: the route, the status, the user, the code of a refusal.

            Args:
                request (Request): The request. `state.user_id` is read after the route has run.

            Returns:
                Response: The route's reply, or its refusal as JSON. Never cached.

            Raises:
                HTTPException: The token check's 401, passed on as it is.
            """
            code = ""
            try:
                response = await inner(request)
            except Refused as refused:
                headers = {"Retry-After": str(refused.retry_after)} if refused.retry_after else None
                response = JSONResponse({"detail": refused.detail, "code": refused.code}, refused.status, headers)
                code = f" code={refused.code}"
            except HTTPException as denied:  # the token check's 401: its body stays what it always was
                log.info(
                    "auth route=%s status=%s user=%s", name, denied.status_code, getattr(request.state, "user_id", "-")
                )
                raise
            response.headers["Cache-Control"] = "no-store"  # these replies carry tokens and account data
            log.info(
                "auth route=%s status=%s user=%s%s",
                name,
                response.status_code,
                getattr(request.state, "user_id", "-"),
                code,
            )
            return response

        return handler


# ---------------------------------------------------------------------------------- bodies


async def read_body(request: Request) -> bytes:
    """Read the request body, 16 KiB at most.

    Args:
        request (Request): The request, its body not read yet.

    Returns:
        bytes: The whole body.

    Raises:
        Refused: 413 `too_large`.
    """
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


def read_fields(
    request: Request,
    body: bytes,
    required: tuple[str, ...],
    optional: tuple[str, ...] = (),
    integers: tuple[str, ...] = (),
) -> dict:
    """Read the body as the fields of a route: text, and whole numbers where the route wants them.

    An empty body means {} and needs no Content-Type: the page posts nothing to the routes that read no
    field, and through the Rust relay such a request arrives with neither Content-Type nor Content-Length.

    Args:
        request (Request): Read for its Content-Type.
        body (bytes): What read_body() returned.
        required (tuple[str, ...]): The text fields that must be there.
        optional (tuple[str, ...]): The text fields that may be missing or null.
        integers (tuple[str, ...]): The whole numbers that must be there.

    Returns:
        dict: Every field named above. An optional one that is missing or null is None.

    Raises:
        Refused: 415 `unsupported_media_type`, 422 `invalid_request`.
    """
    if body and request.headers.get("content-type", "").split(";")[0].strip().lower() != "application/json":
        raise Refused(415, "unsupported_media_type", "Send the request body as application/json.")
    wanted = ", ".join((*required, *(f"{name} (optional)" for name in optional)))
    numbers = f", and as whole numbers: {', '.join(integers)}" if integers else ""
    invalid = Refused(422, "invalid_request", f"Send a JSON object with these text fields: {wanted}{numbers}.")
    try:
        data = json.loads(body or b"{}")
    except (ValueError, RecursionError):
        raise invalid from None
    if not isinstance(data, dict):
        raise invalid
    fields = {}
    for name in integers:
        value = data.get(name)
        if isinstance(value, bool) or not isinstance(value, int):
            raise invalid
        fields[name] = value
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
    """Write a moment the way the API does.

    Args:
        moment (datetime): A moment with its time zone.

    Returns:
        str: ISO 8601 in UTC, with microseconds and a `Z`.
    """
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def account_json(row: dict) -> dict:
    """Build the Account of the API. The password hash stays behind.

    Args:
        row (dict): From store.accounts.account().

    Returns:
        dict: The account, its ways to sign in and its passkeys.
    """
    has = {
        "password": row["password_hash"],
        "passkey": row["passkeys"],
        "apple": "apple" in row["providers"],
        "google": "google" in row["providers"],
    }
    return {
        "id": str(row["id"]),
        "name": row["display_name"] or row["name"],
        "email": row["email"],
        "methods": [method for method, present in has.items() if present],
        "passkeys": [
            {
                "id": key["credential_id"],
                "name": key["name"],
                "created_at": _when(key["created_at"]),
                "last_used_at": key["last_used_at"] and _when(key["last_used_at"]),
            }
            for key in row["passkeys"]
        ],
        "created_at": _when(row["created_at"]),
    }


def auth_result(row: dict, created: bool = False) -> dict:
    """Build the AuthResult of the API.

    Args:
        row (dict): From store.accounts.account().
        created (bool): Whether this very sign-in made the account.

    Returns:
        dict: The relay's signed token for this user, the account, and `created`.
    """
    return {
        "token": config.make_token(row["id"], row["token_version"]),
        "account": account_json(row),
        "created": created,
    }


def signed_in(request: Request, row: dict, *, created: bool = False, status: int = 200) -> JSONResponse:
    """Build the reply of a sign-in: the last step of every route that hands out a token.

    A disabled account is told so only once the credentials have verified (here, and in the transaction
    of a password reset), so it says nothing to someone without them.

    Args:
        request (Request): The request. The user's id is noted on it for the log line.
        row (dict): From store.accounts.account().
        created (bool): Whether this very sign-in made the account.
        status (int): The HTTP status.

    Returns:
        JSONResponse: The AuthResult.

    Raises:
        Refused: 403 `account_disabled`.
    """
    request.state.user_id = row["id"]
    # The token handed out below must work on the next request, whatever the token check still
    # remembers: app.account and app.pair change users behind this process's back.
    users.forget(row["id"])
    if row["revoked_at"] is not None:
        raise Refused(403, "account_disabled", "This account is disabled.")
    return JSONResponse(auth_result(row, created), status)


async def load_account(user_id: UUID) -> dict:
    """Load the account of a user this request has authenticated.

    Args:
        user_id (UUID): The user.

    Returns:
        dict: From store.accounts.account().

    Raises:
        HTTPException: The token check's 401: the account was deleted since.
    """
    row = await store.accounts.account(user_id=user_id)
    if row is None:
        raise HTTPException(status_code=401, detail="missing or invalid token")
    return row


async def caller(request: Request, user: User = Depends(current_user)) -> User:
    """Check the token, and note the user for the log line.

    Args:
        request (Request): The request.
        user (User): Who the token speaks for.

    Returns:
        User: The same user.
    """
    request.state.user_id = user.id  # for the log line
    return user


# ------------------------------------------------------------------ passwords and guesses


def busy() -> Refused:
    """Make the refusal for when too many passwords are being hashed.

    Returns:
        Refused: 429 `busy`, to raise.
    """
    return Refused(429, "busy", "The relay is busy: try again in a moment.", 2)


def weak_password() -> Refused:
    """Make the refusal of a new password.

    Returns:
        Refused: 422 `weak_password`, to raise.
    """
    return Refused(422, "weak_password", "The password must have 8 to 128 characters and must not be the email.")


def gate(key: str | None) -> None:
    """Let one more guess through, or refuse it. Called before a password is checked.

    Whoever passes has one attempt counted until signin.throttle.unthrottle(key) says the secret was right.

    Args:
        key (str | None): A normalised email or a user id. None: an email that cannot exist, nothing to count.

    Raises:
        Refused: 429 `busy`, or 429 `too_many_attempts` with the seconds to wait.
    """
    if signin.passwords.hash_queue_full():
        raise busy()
    wait = signin.throttle.throttled(key) if key else 0
    if wait:
        raise Refused(429, "too_many_attempts", "Too many failed attempts: try again later.", wait)


async def hash_password(password: str) -> str:
    """Hash a new password.

    Args:
        password (str): Already normalised, by signin.validation.new_password().

    Returns:
        str: What the account's row keeps.

    Raises:
        Refused: 429 `busy`.
    """
    try:
        return await signin.passwords.hash_password(password)
    except signin.passwords.Busy:
        raise busy() from None


async def check_password(password: str, stored: str | None) -> bool:
    """Compare a password with a stored hash. Costs one hash even when there is none to compare with.

    Args:
        password (str): As it was typed: it is normalised here.
        stored (str | None): The account's hash. None: no such account, or one without a password.

    Returns:
        bool: True when they match.

    Raises:
        Refused: 429 `busy`.
    """
    try:
        return await signin.passwords.check_password(signin.validation.nfkc(password), stored)
    except signin.passwords.Busy:
        raise busy() from None


async def check_current_password(user_id: UUID, stored: str, given: str | None) -> None:
    """Ask for the current password again before something the bearer token alone must not do.

    That is adding a passkey, changing the password, and deleting an account that has a password.
    Removing a passkey takes the token only. Guesses are counted per user.

    Args:
        user_id (UUID): The user whose guesses are counted.
        stored (str): The account's hash.
        given (str | None): What was typed. None: the field was not sent, refused without counting a guess.

    Raises:
        Refused: 403 `wrong_password`, 429 `too_many_attempts` or `busy`.
    """
    wrong = Refused(403, "wrong_password", "The current password is wrong.")
    if given is None:
        raise wrong
    gate(str(user_id))
    if not await check_password(given, stored):
        raise wrong
    signin.throttle.unthrottle(str(user_id))


# --------------------------------------------------------------------------------- passkeys


def passkey_host(request: Request) -> str:
    """Find the relying-party id for the page that is asking.

    From its Origin header, never from the request's own address: behind the Rust relay that says nothing.

    Args:
        request (Request): Read for its Origin.

    Returns:
        str: The host a passkey made or used on this page belongs to.

    Raises:
        Refused: 403 `origin_not_allowed`, with the address to open or the setting to change.
    """
    origin = request.headers.get("origin")
    rp_id = signin.passkeys.passkey_rp_id(origin)
    if rp_id is None:
        public, here = signin.passkeys.public_origin(), signin.passkeys.shown_origin(origin)
        if here and here.startswith("https://"):
            detail = (
                f"Passkeys are tied to one address. This page is open at {here} and this relay's PUBLIC_URL "
                f"is {public}. To use passkeys here, set PUBLIC_URL={here} in .env on the Mac and restart "
                "the Python relay."
            )
        else:  # no Origin, or an http address other than localhost: no browser makes a passkey there
            detail = (
                f"Passkeys are tied to one address. Open the relay at http://localhost on the Mac, or at "
                f"its PUBLIC_URL when that is an https address (it is {public})."
            )
        raise Refused(403, "origin_not_allowed", detail)
    return rp_id


def passkey_invalid() -> Refused:
    """Make the refusal of a passkey. Why it was refused is never told.

    Returns:
        Refused: 401 `passkey_invalid`, to raise.
    """
    return Refused(401, "passkey_invalid", "This passkey was not accepted.")
