"""Sign in through a Supabase project, the OAuth2 server: its access token is traded once for the relay's own."""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import ssl
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

import certifi

from .. import config
from .challenges import spend
from .encoding import unb64url
from .id_tokens import MAX_ID_TOKEN, Identity, ProviderUnavailable, TokenRefused, _json_object
from .passwords import Busy
from .validation import clean_email, clean_name

log = logging.getLogger("relay.signin")

ASK_TIMEOUT_S, ASK_MAX_BYTES = 5, 64 * 1024
MAX_AGE_S = 300  # the page trades a token seconds after it got it: an older one was picked up somewhere
# Questions to the project at once, on threads of their own: a slow project, or a flood of made-up tokens, holds none of
# the threads that the rest of the relay shares.
MAX_ASKING = 8
# ponytail: such a flood fills these slots, and real sign-ins are told `busy` meanwhile, as with the password hashes.
# Check the token's signature against the project's keys before taking a slot, if that is ever seen.
_asking = 0  # how many there are now. Only the event loop touches it.
_ask_pool = ThreadPoolExecutor(max_workers=MAX_ASKING, thread_name_prefix="supabase")


def _ask(token: str) -> dict | None:
    """Ask the project who an access token speaks for. Blocking.

    The project checks the signature and the expiry, and that the session and the user are still there, not banned.

    `verify_access_token` runs this on a thread of `_ask_pool`, once the shape and the age of the token have passed and
    a place among `MAX_ASKING` is free. It sends `GET /user` with the project's publishable key and the token itself,
    the request that the page's `cameBack` also makes for the session that a mail's link brings. Only 401 and 403 mean a
    refused token; any other status, a timeout or a broken reply goes up and becomes `provider_unavailable`. In the
    tests the address leads to `SupabaseProject` on this machine, whose `who` answers.

    Args:
        token (str): The access token.

    Returns:
        dict | None: The user. None: the project refuses the token.

    Raises:
        ValueError: The reply is not a JSON object. Other errors (the network, TLS, another status) pass through.
    """
    headers = {"Authorization": f"Bearer {token}", "apikey": config.SUPABASE_KEY}
    request = urllib.request.Request(f"{config.SUPABASE_AUTH_URL}/user", headers=headers)
    context = ssl.create_default_context(cafile=certifi.where())
    try:
        with urllib.request.urlopen(request, timeout=ASK_TIMEOUT_S, context=context) as reply:
            user = json.loads(reply.read(ASK_MAX_BYTES))
    except urllib.error.HTTPError as error:
        if error.code not in (401, 403):
            raise
        log.info("supabase refused an access token: HTTP %s", error.code)  # 401 every time: look at SUPABASE_KEY
        return None
    if not isinstance(user, dict):
        raise ValueError("the project's reply is not a JSON object")
    return user


async def verify_access_token(token: str) -> Identity:
    """Have the project check an access token, and spend it: it buys one relay token.

    It carries no nonce of this relay. What protects it is its age, and that it is good once: a restart forgets the
    spent ones, the age still holds.

    Only `supabase` calls this, with the token that the page's `enter` sent. The free checks come first, the shape and
    the age; then a place among `MAX_ASKING`, counted in `_asking` on the event loop alone, and the question to the
    project on a thread of `_ask_pool`, while other requests go on. The project's answer is checked next: a real,
    signed-in user, no verified second factor, no email account whose address the project never confirmed, and the same
    `sub` as the token. The token is spent last, under the hash of its first two parts, so its twin with another
    signature counts as the same; two requests with one token can both wait for the project, but only one gets past
    `spend`. `recovery` tells `_identity_sign_in` to end what was handed out before.

    Args:
        token (str): What Supabase Auth gave the page.

    Returns:
        Identity: Who signed in. `email` only when the project has confirmed it. Of `user_metadata`, which the user
            writes, only the name is taken, to be shown. `recovery` is true when the session began with the link of a
            mail, as after "Forgot password?". Supabase calls it `otp`, or `recovery` when the mail was asked for with
            a PKCE challenge.

    Raises:
        TokenRefused: `invalid_token`: anything in the token, or one already used.
        ProviderUnavailable: The project does not answer right now.
        Busy: MAX_ASKING questions wait for the project already.
    """
    global _asking
    invalid, parts = TokenRefused("invalid_token"), token.split(".")
    if len(token) > MAX_ID_TOKEN or len(parts) != 3 or not all(map(unb64url, parts)):
        raise invalid
    claims = _json_object(parts[1]) or {}  # not believed until the project has vouched for the token, below
    issued, now = claims.get("iat"), time.time()
    if type(issued) is not int or not now - MAX_AGE_S < issued < now + 60:
        raise invalid
    if _asking >= MAX_ASKING:
        raise Busy
    _asking += 1
    try:
        user = await asyncio.get_running_loop().run_in_executor(_ask_pool, _ask, token)
    except Exception as error:  # network, TLS, 5xx, JSON
        log.warning("supabase did not say who signs in: %s", type(error).__name__)
        raise ProviderUnavailable from None
    finally:
        _asking -= 1
    if user is None or user.get("is_anonymous") is not False or user.get("role") != "authenticated":
        raise invalid
    # A second factor: the page cannot ask for it, and Supabase wants it for a new password, so whoever added one with a
    # stolen password would survive every reset. The project's owner removes it; MFA stays switched off there.
    if any(isinstance(f, dict) and f.get("status") == "verified" for f in user.get("factors") or []):
        log.info("supabase: a user with a second factor is refused")
        raise invalid
    # "Confirm email" switched off in the project: then nobody proved the address of an email account.
    for found in user.get("identities") or []:
        if isinstance(found, dict) and found.get("provider") == "email":
            if (found.get("identity_data") or {}).get("email_verified") is not True:
                log.info("supabase: an email account whose address was not confirmed is refused")
                raise invalid
    # `client_id`: the token was given to another app, one that signs its users in with this project.
    if not claims.get("sub") or claims["sub"] != user.get("id") or claims.get("client_id"):
        raise invalid
    # Spent without its signature: an ES256 one has a twin that verifies as well.
    if not spend(hashlib.sha256(f"{parts[0]}.{parts[1]}".encode()).digest(), issued + MAX_AGE_S):
        raise invalid
    email, name = user.get("email"), (user.get("user_metadata") or {}).get("name")
    methods = claims.get("amr") if isinstance(claims.get("amr"), list) else []
    return Identity(
        "supabase",
        user["id"],
        clean_email(email) if isinstance(email, str) and user.get("email_confirmed_at") else None,
        clean_name(name) if isinstance(name, str) else None,
        recovery=any((m.get("method") if isinstance(m, dict) else m) in ("otp", "recovery") for m in methods),
    )
