"""Signing in: /v1/auth/*. By email and password, Apple, Google or Supabase, with a passkey, with an app code."""

from __future__ import annotations

from fastapi import APIRouter, Request
from fastapi.responses import Response

from ... import config, signin, store, users
from . import common

router = APIRouter(route_class=common.AccountRoute)


def _invite_invalid() -> common.Refused:
    """Make the refusal of an invite code: the same for one unknown, used, expired or bound to another email.

    `_invite_for` raises it when the look into `auth_codes` finds nothing usable, and `email_signup` and
    `_identity_sign_in` when `create_account` found the code gone at the moment of writing, because another sign-up used
    it in between. One sentence for every reason tells nobody whether a code exists. The page then shows the code field
    on its card (`codeAsked`), and the app says that the code no longer works and how to print a new one.

    Returns:
        common.Refused: 403 `invite_invalid`, to raise.
    """
    return common.Refused(403, "invite_invalid", "This invite code is not valid.")


async def _invite_for(email: str | None, typed: str | None, *, needed: bool) -> str | None:
    """Look at the invite code of a new account. Nothing is used up: store.accounts.create_account() does that.

    `email_signup` calls this after the email, the password and the name have passed and before the password is hashed,
    so a bad code costs no hash; `_identity_sign_in` calls it once a provider has vouched and no account has the
    address. Each caller decides `needed`: `SIGN_UP=invite` for everybody, and for the relay's own form also beside a
    Supabase project, which confirms addresses where this form does not. The look is one query in `auth_codes` through
    `find_code` and reserves nothing, so two requests with one code can both pass here, and only the transaction of
    `create_account` lets one of them through.

    Args:
        email (str | None): The email of the new account, None when the provider gave none.
        typed (str | None): The code as it was typed. Not even looked at when none is needed.
        needed (bool): False: this account may be made without one.

    Returns:
        str | None: The code, hashed. None: no code is needed.

    Raises:
        Refused: 403 `invite_required` or `invite_invalid`.
    """
    if not needed:
        return None
    if typed is None:
        raise common.Refused(403, "invite_required", "A new account needs an invite code.")
    invite = signin.codes.hash_code(signin.codes.normalize_code(typed))
    code = await store.codes.find_code(invite, "invite")
    if code is None or code["email"] not in (None, email):  # an invite bound to an email only works for it
        raise _invite_invalid()
    return invite


# --------------------------------------------------------------------------------- sign-in


@router.get("/v1/auth/config")
async def auth_config() -> dict:
    """Say what a sign-in screen can offer on this relay. No token needed.

    Both sign-in screens start here. The page's `askForWays` asks at each opening, before it draws its card, and the
    app's `authConfig` when a relay is reached for the first time (`reach`) or its sign-in screen appears without
    knowing it (`loadSignInConfig`). Only settings are read, but the answer still comes from this relay: behind the Rust
    relay a 502 means that the Python relay is down, which the app tells apart from the 404 or 405 of a relay without
    accounts. With `supabase_url` and `supabase_key` the page talks to the project itself, starting with its
    `GET /settings` for the buttons to draw; `providers` decides which buttons the app shows, and `signup` whether a new
    account is asked for a code.

    Returns:
        dict: `providers`, `google_client_id` (None: Google is off) and `signup` (`open` or `invite`). With a
            Supabase project also `supabase_url` and `supabase_key`, with which the page signs in there, and
            `page_url`, the address of the page that Supabase can send people back to.
    """
    providers = ["email", "passkey", *(p for p in ("apple", "google") if signin.id_tokens.provider_audience(p))]
    found = {"providers": providers, "google_client_id": config.GOOGLE_CLIENT_ID or None, "signup": config.SIGN_UP}
    if config.SUPABASE_AUTH_URL:
        providers.append("supabase")
        found |= {
            "supabase_url": config.SUPABASE_AUTH_URL,
            "supabase_key": config.SUPABASE_KEY,
            "page_url": config.PUBLIC_URL,
        }
    return found


@router.post("/v1/auth/challenge")
async def challenge(request: Request) -> dict:
    """Give out the nonce of one Apple or Google sign-in. Stateless: issuing one stores nothing.

    Of the two clients only the app asks for this, right before one of its own Apple or Google buttons is used:
    `refreshChallenge` keeps a nonce ready for Apple, and `signInWithGoogle` fetches one before the web sheet opens. The
    app hands its hash to the provider, which signs it into the ID token, and sends the nonce itself back to `apple` or
    `google`, where `verify_id_token` compares the two and spends it. The page never comes here: its Google and Apple
    buttons go through the Supabase project. The body is read only to refuse one that is too large.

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

    The page's sign-in card calls this when it does not go through a Supabase project, and so does the app's
    `signInWithEmail`. The order matters: the row is read, `gate` counts the guess for this email, and the hash is
    queued at once, with nothing else running in between, so guesses sent side by side cannot outrun the limit and a
    counted guess is never turned away as busy. The hash runs on one of the two scrypt threads (scrypt is the slow
    password hash) while the event loop, the one thread on which all requests take turns, serves others; a wrong
    password and an unknown address cost one hash each and get one answer. Only a right password clears the count with
    `unthrottle`. A hash made at a lower cost is replaced here, while the password is in clear, by a `set_password` that
    leaves the tokens alone. `signed_in` says `account_disabled` last, to somebody who has proved the password.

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
    """Create an account with an email and a password, and sign in to it.

    Nothing confirms the email here. So with a Supabase project, which does confirm it, this route makes accounts with
    an invite code only: otherwise anyone could take an address and keep its owner from signing in there.

    The app's `signUp` and the page's Create account card come here, the card only when it does not go through a
    project. The checks that cost nothing come first, then `_invite_for`, then the hash on a scrypt thread, and only
    then `create_account`, which checks the code once more in its transaction, since another sign-up may have used it
    while the hash ran. The 201 and `created` send the page to its Account tab, and the app keeps the token with
    `finishSignIn`.

    Args:
        request (Request): The body holds `email`, `password` and `name`, and `invite_code` where one is needed.

    Returns:
        Response: 201 with the AuthResult.

    Raises:
        Refused: 422 `invalid_email`, `weak_password` or `invalid_name`, 403 `invite_required` or `invite_invalid`,
            409 `email_in_use`, 429 `busy`.
    """
    fields = common.read_fields(
        request, await common.read_body(request), ("email", "password", "name"), ("invite_code",)
    )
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
    # ponytail: without an invite only the price of a hash slows down who makes accounts by the thousand. A relay that
    # the whole internet reaches wants Supabase in front, which counts requests (its captcha the page cannot answer).
    invite = await _invite_for(
        email, fields["invite_code"], needed=config.SIGN_UP == "invite" or bool(config.SUPABASE_AUTH_URL)
    )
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

    `app.account reset` has printed the code on the Mac before; the app's `resetPassword` and the page's “Forgot
    password?” card for a password of the relay bring it here. The new password is checked first and the hash queue
    next, so a refusal costs nothing, then `find_code` looks at the code before a hash is spent on it. `reset_password`
    does the rest in one transaction. After it, `unthrottle` frees an email that wrong passwords had locked,
    `users.forget` makes the old tokens fail on the next request, and `expire_app_codes` ends the QR codes still on a
    screen. The Rust relay may take an old token for up to 30 seconds more, until it reads the row again.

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

    `apple` and `google` only choose the names; everything else happens here. The provider is looked at before the body,
    so a relay without it answers 404 to whatever comes, and `verify_id_token` checks the token before any account is
    looked for; it may first fetch the provider's keys on a thread while other requests go on. `TokenRefused` and
    `ProviderUnavailable` come from `signin`, which knows nothing of HTTP, and become refusals with a status here.
    `_identity_sign_in` takes over once the identity is proven.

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
    return await _identity_sign_in(request, identity, fields["invite_code"], fields.get("name"))


async def _identity_sign_in(
    request: Request, identity: signin.id_tokens.Identity, invite_code: str | None, name: str | None = None
) -> Response:
    """Sign in whoever a provider vouches for, and make the account the first time.

    `_provider_sign_in` for Apple and Google, and `supabase` for the project, end here once somebody has vouched for the
    person. The identity is looked up in `identities` first, and a known one only signs in; when its session began with
    the link of a mail, the token version moves first, the remembered row is dropped and the app codes end, as after a
    reset. A new one meets the checks in this order: an address that has an account already gets `email_in_use` before
    any code is asked for, then comes `_invite_for`, then `create_account`, which writes the user and the identity in
    one transaction. When the same person has just signed up on another device, `create_account` says 'identity' and the
    account it made is read instead. `signed_in` comes last, and says `account_disabled` only now that the identity is
    proven.

    Args:
        request (Request): The request.
        identity (signin.id_tokens.Identity): Who it is, verified.
        invite_code (str | None): As it was typed. Read for a new account only, and only where one is needed.
        name (str | None): The name to show when the identity has none.

    Returns:
        Response: 200 with the AuthResult, `created` true for a new account.

    Raises:
        Refused: 409 `email_in_use`, 403 `invite_required`, `invite_invalid` or `account_disabled`.
    """
    key, created = (identity.provider, identity.subject), False
    row = await store.accounts.account(identity=key)
    if row is not None and identity.recovery:
        # The password was lost or stolen: what was handed out with it ends, as after route 5.
        await store.accounts.bump_token_version(row["id"])
        users.forget(row["id"])
        await store.codes.expire_app_codes(row["id"])
        row = await common.load_account(row["id"])
    if row is None:
        # A new account. Nothing is linked by email: an address that already has an account
        # signs in the way that account does.
        in_use = common.Refused(
            409, "email_in_use", "An account with this email already exists: sign in with your password."
        )
        if identity.email and await store.accounts.account(email=identity.email):
            raise in_use
        invite = await _invite_for(identity.email, invite_code, needed=config.SIGN_UP == "invite")
        # Apple hands the name to the app, once.
        name = identity.name or signin.validation.clean_name(name or "")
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

    The app's Sign in with Apple button sends this with the token of the system sheet (`signInWithApple`), and only
    where `APPLE_BUNDLE_ID` is set. Apple gives the person's name once, to the app at the first authorisation and never
    in the token, so the app keeps it and sends it along until a sign-in succeeds; `_identity_sign_in` uses it for a new
    account only. Everything else is `_provider_sign_in`.

    Args:
        request (Request): The body holds `identity_token` and `nonce`. For a new account `name`, and `invite_code`
            where one is needed.

    Returns:
        Response: As _provider_sign_in() answers.

    Raises:
        Refused: As _provider_sign_in() refuses.
    """
    return await _provider_sign_in(request, "apple", "identity_token", ("name", "invite_code"))


@router.post("/v1/auth/google")
async def google(request: Request) -> Response:
    """Sign in with Google.

    The app's own Google button ends here (`signInWithGoogle`): it has traded the code of its web sheet for the ID token
    at Google's token endpoint, and passes that token on. The page has no such button: its Google button goes through
    the Supabase project and the route `supabase`. Google puts the name into the token itself, so no `name` field is
    read.

    Args:
        request (Request): The body holds `id_token` and `nonce`, and `invite_code` for a new account where one is
            needed.

    Returns:
        Response: As _provider_sign_in() answers.

    Raises:
        Refused: As _provider_sign_in() refuses.
    """
    return await _provider_sign_in(request, "google", "id_token", ("invite_code",))


@router.post("/v1/auth/supabase")
async def supabase(request: Request) -> Response:
    """Trade an access token of the Supabase project for the relay's own token.

    The access token is used up once it has verified, even if the account is then refused: after
    `invite_required` the page signs in at the project again and comes back with a new token and the code.

    The page's `enter` calls this after somebody has signed in at the project: with Google or Apple through
    `/authorize`, with a password through `/token`, or with the link of a mail. The app never calls it: it opens the
    page in its sign-in sheet and gets a one-time code from there. `verify_access_token` asks the project on a thread,
    so the event loop serves other requests while it waits, and the token is spent the moment it holds. Its three
    refusals become 401, 503 and 429 here; `_identity_sign_in` does the rest. On the page `invite_required` brings up
    the code field, and `email_in_use` switches the card to the relay's own password form.

    Args:
        request (Request): The body holds `access_token`, and `invite_code` for a new account where one is needed.

    Returns:
        Response: As _identity_sign_in() answers.

    Raises:
        Refused: 404 `provider_disabled`, 401 `invalid_token`, 503 `provider_unavailable`, 429 `busy`, then as
            _identity_sign_in() refuses.
    """
    if not config.SUPABASE_AUTH_URL:
        raise common.Refused(404, "provider_disabled", "Sign in with Supabase is not set up on this relay.")
    fields = common.read_fields(request, await common.read_body(request), ("access_token",), ("invite_code",))
    try:
        identity = await signin.supabase.verify_access_token(fields["access_token"])
    except signin.id_tokens.TokenRefused as refused:
        raise common.Refused(401, refused.code, "This Supabase access token is not accepted.") from None
    except signin.id_tokens.ProviderUnavailable:
        raise common.Refused(
            503, "provider_unavailable", "The Supabase project does not answer right now: try again in a moment."
        ) from None
    except signin.passwords.Busy:
        raise common.busy() from None
    return await _identity_sign_in(request, identity, fields["invite_code"])


# -------------------------------------------------------------------------------- passkeys


@router.post("/v1/auth/passkey/options")
async def passkey_options(request: Request) -> dict:
    """Give the page what navigator.credentials.get() needs to sign in. Stateless, like /v1/auth/challenge.

    The page's `passkeySignIn` sends this first; the browser then asks the person for the passkey, and `passkey_login`
    gets what it signed. Nobody is known yet, so every caller gets the same kind of answer, and the purpose `passkey`
    keeps this challenge apart from one made to add a passkey. `passkey_host` refuses a page that is open at another
    address than `PUBLIC_URL` or `http://localhost`, before a challenge is made. The app has no passkey of its own: its
    sign-in sheet opens the page, which comes here.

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

    This is the second of the page's two requests in `passkeySignIn`, after `passkey_options` and the browser's question
    to the person. Nothing is spent before everything has held: `passkey_client_data` reads what the browser was asked,
    the row comes from the table `passkeys`, and `passkey_assertion` checks the signature with the stored key. Spending
    the challenge in memory, then moving the counter in one statement, decides between two copies of one assertion sent
    at the same moment: the second finds the challenge spent. Every failure of the passkey gets the same
    `passkey_invalid`, so the reply never says which part was wrong. The page then opens its practice tab, or hands a
    code to the app when the app's sheet had opened it.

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

    The app comes here in two ways: after it has scanned the QR code of the page's Connect an iPhone (`reach` with the
    code of the link), and at the end of `signInOnPage`, with the verifier that only its sheet knows. `app_code` has
    made the code before, for somebody signed in on the page. The code is used up first, in the one statement of
    `consume_code`, so two phones that bring it at once cannot both get in, and a wrong verifier burns it too. The app
    keeps the token of the reply in its Keychain (`finishSignIn`).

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
