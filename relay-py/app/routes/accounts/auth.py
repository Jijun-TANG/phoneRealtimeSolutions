"""Signing in: /v1/auth/*. By email and password, by Apple or Google, with a passkey, with an app code."""

from __future__ import annotations

from fastapi import APIRouter, Request
from fastapi.responses import Response

from ... import config, signin, store, users
from . import common

router = APIRouter(route_class=common.AccountRoute)


def _invite_invalid() -> common.Refused:
    """Make the refusal of an invite code: the same for one unknown, used, expired or bound to another email.

    Returns:
        common.Refused: 403 `invite_invalid`, to raise.
    """
    return common.Refused(403, "invite_invalid", "This invite code is not valid.")


def _usable_invite(code: dict | None, email: str | None) -> None:
    """Refuse an invite that cannot make this account.

    Args:
        code (dict | None): From store.codes.find_code(). None: unknown, used or expired.
        email (str | None): The email of the new account, None when the provider gave none.

    Raises:
        Refused: 403 `invite_invalid`.
    """
    if code is None or code["email"] not in (None, email):  # an invite bound to an email only works for it
        raise _invite_invalid()


# --------------------------------------------------------------------------------- sign-in


@router.get("/v1/auth/config")
async def auth_config() -> dict:
    """Say what a sign-in screen can offer on this relay. No token needed.

    Returns:
        dict: `providers`, `google_client_id` (None: Google is off) and `signup`.
    """
    providers = ["email", "passkey", *(p for p in ("apple", "google") if signin.id_tokens.provider_audience(p))]
    return {"providers": providers, "google_client_id": config.GOOGLE_CLIENT_ID or None, "signup": "invite"}


@router.post("/v1/auth/challenge")
async def challenge(request: Request) -> dict:
    """Give out the nonce of one Apple or Google sign-in. Stateless: issuing one stores nothing.

    Args:
        request (Request): No field of its body is read.

    Returns:
        dict: `nonce`, and `expires_in` in seconds.
    """
    await common.read_body(request)  # no field is read: whatever came is not looked at, only its size
    return {"nonce": signin.challenges.new_challenge("signin"), "expires_in": signin.challenges.CHALLENGE_TTL_S}


@router.post("/v1/auth/email/login")
async def email_login(request: Request) -> Response:
    """Sign in with an email and a password.

    Args:
        request (Request): The body holds `email` and `password`.

    Returns:
        Response: 200 with the AuthResult.

    Raises:
        Refused: 401 `invalid_credentials`, 403 `account_disabled`, 429 `too_many_attempts` or `busy`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("email", "password"))
    email = signin.validation.clean_email(fields["email"])
    row = await store.accounts.account(email=email) if email else None
    common.gate(email)
    # One hash whether the account exists or not, and one answer: nothing tells the two apart.
    if not await common.check_password(fields["password"], row["password_hash"] if row else None):
        raise common.Refused(401, "invalid_credentials", "Wrong email or password.")
    signin.throttle.unthrottle(email)
    if row["revoked_at"] is None and signin.passwords.needs_rehash(row["password_hash"]):
        try:  # the stored hash is below today's cost, and this is the one moment the password is here
            fresh = await signin.passwords.hash_password(signin.validation.nfkc(fields["password"]))
            await store.accounts.set_password(row["id"], row["password_hash"], fresh, bump=False)
        except signin.passwords.Busy:
            pass  # the next login does it
    return common.signed_in(request, row)


@router.post("/v1/auth/email/signup")
async def email_signup(request: Request) -> Response:
    """Create an account with an invite code, an email and a password, and sign in to it.

    Args:
        request (Request): The body holds `email`, `password`, `name` and `invite_code`.

    Returns:
        Response: 201 with the AuthResult.

    Raises:
        Refused: 422 `invalid_email`, `weak_password` or `invalid_name`, 403 `invite_invalid`, 409 `email_in_use`,
            429 `busy`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("email", "password", "name", "invite_code"))
    email = signin.validation.clean_email(fields["email"])
    if email is None:
        raise common.Refused(422, "invalid_email", "This is not an email address.")
    password = signin.validation.new_password(fields["password"], email)
    if password is None:
        raise common.weak_password()
    name = signin.validation.clean_name(fields["name"])
    if name is None:
        raise common.Refused(422, "invalid_name", "The name must have 1 to 80 characters.")
    # The invite is looked at before the password is hashed (a bad one costs nothing) and consumed
    # in the transaction that writes the account (a signup that fails does not burn it).
    invite = signin.codes.hash_code(signin.codes.normalize_code(fields["invite_code"]))
    _usable_invite(await store.codes.find_code(invite, "invite"), email)
    made = await store.accounts.create_account(
        email=email, display_name=name, password_hash=await common.hash_password(password), invite_hash=invite
    )
    if made == "invite":
        raise _invite_invalid()
    if made == "email":
        raise common.Refused(409, "email_in_use", "An account with this email already exists.")
    return common.signed_in(request, await common.load_account(made), created=True, status=201)


@router.post("/v1/auth/email/reset")
async def email_reset(request: Request) -> Response:
    """Set a new password with a reset code, and sign in.

    The old password, every earlier token, the passkeys, the other reset codes and the app codes not yet
    exchanged stop working.

    Args:
        request (Request): The body holds `email`, `code` and `password`, the new one.

    Returns:
        Response: 200 with the AuthResult.

    Raises:
        Refused: 422 `weak_password`, 403 `code_invalid` or `account_disabled`, 429 `busy`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("email", "code", "password"))
    email = signin.validation.clean_email(fields["email"])
    password = signin.validation.new_password(fields["password"], email)
    if password is None:
        raise common.weak_password()
    if email is None:
        raise common.Refused(403, "code_invalid", "This reset code is not valid.")
    # No count of wrong codes, and no look at the count of wrong passwords: a reset code is the
    # way out of a locked email. It is 50 random bits from the Mac, a wrong one costs no hash,
    # and a lock here would let anyone who knows the address keep its owner out for good.
    if signin.passwords.hash_queue_full():
        raise common.busy()
    code_hash = signin.codes.hash_code(signin.codes.normalize_code(fields["code"]))
    code = await store.codes.find_code(code_hash, "reset")  # a wrong code costs no hash
    if code is None or code["email"] != email:
        raise common.Refused(403, "code_invalid", "This reset code is not valid.")
    done = await store.accounts.reset_password(code_hash, email, await common.hash_password(password))
    if done == "code":
        raise common.Refused(403, "code_invalid", "This reset code is not valid.")
    if done == "disabled":
        raise common.Refused(403, "account_disabled", "This account is disabled.")
    signin.throttle.unthrottle(email)  # the wrong passwords counted against this email are forgiven
    users.forget(done)  # the version moved: the old tokens die now, the new one works now
    await store.codes.expire_app_codes(done)
    return common.signed_in(request, await common.load_account(done))


async def _provider_sign_in(request: Request, provider: str, token_field: str, optional: tuple[str, ...]) -> Response:
    """Sign in with Apple or Google, and make the account the first time.

    The nonce is spent once the ID token has verified, even if the account is then refused: after
    `invite_required` the app needs a new nonce and a new ID token.

    Args:
        request (Request): The body holds the ID token, the nonce of /v1/auth/challenge and the optional fields.
        provider (str): `apple` or `google`.
        token_field (str): What this route calls the ID token.
        optional (tuple[str, ...]): The fields this route may get: `invite_code`, and Apple's `name`.

    Returns:
        Response: 200 with the AuthResult, `created` true for a new account.

    Raises:
        Refused: 404 `provider_disabled`, 401 `invalid_token` or `nonce_invalid`, 503 `provider_unavailable`,
            409 `email_in_use`, 403 `invite_required`, `invite_invalid` or `account_disabled`.
    """
    brand = provider.title()
    if not signin.id_tokens.provider_audience(provider):
        raise common.Refused(404, "provider_disabled", f"Sign in with {brand} is not set up on this relay.")
    fields = common.read_fields(request, await common.read_body(request), (token_field, "nonce"), optional)
    try:
        identity = await signin.id_tokens.verify_id_token(provider, fields[token_field], fields["nonce"])
    except signin.id_tokens.TokenRefused as refused:
        detail = (
            "The sign-in nonce is not valid: ask for a new one and sign in again."
            if refused.code == "nonce_invalid"
            else f"This {brand} identity token is not accepted."
        )
        raise common.Refused(401, refused.code, detail) from None
    except signin.id_tokens.ProviderUnavailable:
        raise common.Refused(
            503, "provider_unavailable", f"The keys of {brand} cannot be fetched right now: try again in a moment."
        ) from None
    key, created = (provider, identity.subject), False
    row = await store.accounts.account(identity=key)
    if row is None:
        # A new account. Nothing is linked by email: an address that already has an account
        # signs in the way that account does.
        in_use = common.Refused(
            409, "email_in_use", "An account with this email already exists: sign in with your password."
        )
        if identity.email and await store.accounts.account(email=identity.email):
            raise in_use
        if fields["invite_code"] is None:
            raise common.Refused(403, "invite_required", "A new account needs an invite code.")
        invite = signin.codes.hash_code(signin.codes.normalize_code(fields["invite_code"]))
        _usable_invite(await store.codes.find_code(invite, "invite"), identity.email)
        # Apple hands the name to the app, once.
        name = identity.name or signin.validation.clean_name(fields.get("name") or "")
        made = await store.accounts.create_account(
            email=identity.email, display_name=name, password_hash=None, invite_hash=invite, identity=key
        )
        if made == "invite":
            raise _invite_invalid()
        if made == "email":
            raise in_use
        created = made != "identity"  # 'identity': it signed up on another device a moment ago
        row = await common.load_account(made) if created else await store.accounts.account(identity=key)
    return common.signed_in(request, row, created=created)


@router.post("/v1/auth/apple")
async def apple(request: Request) -> Response:
    """Sign in with Apple.

    Args:
        request (Request): The body holds `identity_token` and `nonce`. For a new account: `invite_code`, and `name`.

    Returns:
        Response: As _provider_sign_in() answers.

    Raises:
        Refused: As _provider_sign_in() refuses.
    """
    return await _provider_sign_in(request, "apple", "identity_token", ("name", "invite_code"))


@router.post("/v1/auth/google")
async def google(request: Request) -> Response:
    """Sign in with Google.

    Args:
        request (Request): The body holds `id_token` and `nonce`, and `invite_code` for a new account.

    Returns:
        Response: As _provider_sign_in() answers.

    Raises:
        Refused: As _provider_sign_in() refuses.
    """
    return await _provider_sign_in(request, "google", "id_token", ("invite_code",))


# -------------------------------------------------------------------------------- passkeys


@router.post("/v1/auth/passkey/options")
async def passkey_options(request: Request) -> dict:
    """Give the page what navigator.credentials.get() needs to sign in. Stateless, like /v1/auth/challenge.

    Args:
        request (Request): Read for its Origin. No field of its body is read.

    Returns:
        dict: `challenge`, `rp_id` and `timeout_ms`.

    Raises:
        Refused: 403 `origin_not_allowed`.
    """
    await common.read_body(request)
    rp_id = common.passkey_host(request)
    return {
        "challenge": signin.challenges.new_challenge("passkey"),
        "rp_id": rp_id,
        "timeout_ms": signin.passkeys.PASSKEY_TIMEOUT_MS,
    }


@router.post("/v1/auth/passkey/login")
async def passkey_login(request: Request) -> Response:
    """Sign in with a passkey.

    Args:
        request (Request): The body holds what navigator.credentials.get() returned, in base64url.

    Returns:
        Response: 200 with the AuthResult.

    Raises:
        Refused: 401 `passkey_invalid`, 403 `account_disabled`.
    """
    fields = common.read_fields(
        request,
        await common.read_body(request),
        ("id", "client_data_json", "authenticator_data", "signature"),
        ("user_handle",),
    )
    try:
        client = signin.passkeys.passkey_client_data(fields["client_data_json"], "webauthn.get", "passkey")
        stored = await store.passkeys.passkey(fields["id"])
        count = signin.passkeys.passkey_assertion(
            stored, client, fields["authenticator_data"], fields["signature"], fields["user_handle"]
        )
    except signin.passkeys.PasskeyRefused:
        raise common.passkey_invalid() from None
    # Everything held. The challenge is spent now and not before: a failed attempt burns nothing.
    # Then the counter, in one statement: the same assertion sent twice at once signs in once.
    spent = signin.challenges.spend_challenge(client.challenge, "passkey")
    if not spent or not await store.passkeys.passkey_used(fields["id"], count):
        raise common.passkey_invalid()
    row = await store.accounts.account(user_id=stored["user_id"])
    if row is None:  # deleted in this very moment
        raise common.passkey_invalid()
    return common.signed_in(request, row)


# ------------------------------------------------------------------------------- app codes


@router.post("/v1/auth/exchange")
async def exchange(request: Request) -> Response:
    """Trade a one-time code for a token: from the page's QR code, or from the web sign-in sheet of the app.

    Args:
        request (Request): The body holds `code`, and the `verifier` when the code was made for a PKCE challenge.

    Returns:
        Response: 200 with the AuthResult.

    Raises:
        Refused: 403 `code_invalid` or `account_disabled`.
    """
    fields = common.read_fields(request, await common.read_body(request), ("code",), ("verifier",))
    invalid = common.Refused(403, "code_invalid", "This code has expired or was already used.")
    # Consumed first, then the verifier: a wrong verifier burns the code, so nobody tries a second one.
    code = await store.codes.consume_code(signin.codes.hash_code(fields["code"]), "app")
    if code is None or not signin.codes.pkce_ok(fields["verifier"], code["challenge"]):
        raise invalid
    row = await store.accounts.account(user_id=code["user_id"])
    if row is None:
        raise invalid
    return common.signed_in(request, row)
