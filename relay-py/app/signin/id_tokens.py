"""Sign in with Apple and Google: their key sets, and the ID tokens those keys sign."""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import math
import ssl
import time
import urllib.request
from dataclasses import dataclass, field

import certifi
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from .. import config
from .challenges import nonce_hash, spend_challenge
from .encoding import unb64url
from .validation import clean_email, clean_name

log = logging.getLogger("relay.signin")

# --------------------------------------------------------------- Apple and Google key sets

JWKS_MAX_BYTES, JWKS_TIMEOUT_S = 64 * 1024, 5
JWKS_FRESH_S, JWKS_KEEP_S = 6 * 3600.0, 24 * 3600.0  # refetched after 6 h; without a new one, trusted 24 h
JWKS_GAP_OK_S, JWKS_GAP_FAILED_S = 300.0, 15.0  # between two fetches: after one that worked, after one that failed
MIN_RSA_BITS = 2048


class ProviderUnavailable(Exception):
    """No usable key set for this provider right now: 503 `provider_unavailable`."""


def _fetch_keys(url: str) -> dict[str, rsa.RSAPublicKey]:
    """Download a provider's RSA keys of 2048 bits and more. Blocking.

    In the relay only `KeySet._fetch` runs this, through `asyncio.to_thread`, while it holds the lock of the provider's
    set; the event loop serves other requests meanwhile. `JWKS_TIMEOUT_S` keeps a provider that does not answer from
    holding the thread for long. In the tests the address leads to `KeyServer` on this machine, which counts each visit.

    Args:
        url (str): Where the provider publishes its key set (JWKS).

    Returns:
        dict[str, rsa.RSAPublicKey]: The keys by `kid`, never empty.

    Raises:
        ValueError: The reply is too large, is not JSON, or holds no usable key. Other errors (the network, TLS, a
            reply without `keys`) pass through.
    """
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    context = ssl.create_default_context(cafile=certifi.where())
    with urllib.request.urlopen(request, timeout=JWKS_TIMEOUT_S, context=context) as reply:
        body = reply.read(JWKS_MAX_BYTES + 1)
    if len(body) > JWKS_MAX_BYTES:
        raise ValueError("the key set is larger than 64 KiB")
    keys = {}
    for jwk in json.loads(body)["keys"]:
        try:
            if jwk["kty"] != "RSA" or jwk.get("use", "sig") != "sig" or not isinstance(jwk["kid"], str):
                continue
            n, e = (int.from_bytes(unb64url(jwk[name]), "big") for name in ("n", "e"))
            key = rsa.RSAPublicNumbers(e, n).public_key()
        except (KeyError, TypeError, ValueError, AttributeError):
            continue  # one malformed entry does not cost the others
        if key.key_size >= MIN_RSA_BITS:
            keys[jwk["kid"]] = key
    if not keys:
        raise ValueError("the key set holds no usable key")
    return keys


@dataclass
class KeySet:
    """One provider's signing keys: fetched when needed, kept in memory, replaced as a whole."""

    keys: dict[str, rsa.RSAPublicKey] = field(default_factory=dict)
    fetched_at: float = -math.inf  # time.monotonic() of the last fetch that worked
    tried_at: float = -math.inf  # and of the last fetch at all
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)  # one fetch at a time

    async def key(self, url: str, kid: str) -> rsa.RSAPublicKey | None:
        """Look a key up. A set that is older than 6 h, or does not hold the key, is fetched again first (see _fetch).

        `verify_id_token` calls it for the `kid` that the token's header names, once the shape of the token has passed.
        Mostly the key is in memory and nothing is waited for; when a fetch is due, the requests that need this provider
        wait for one lock, and those after the first find the set fetched a moment ago. Apple and Google have a `KeySet`
        each in `_key_sets`, so they never wait for each other.

        Args:
            url (str): Where the provider publishes its key set.
            kid (str): The key id a token names.

        Returns:
            rsa.RSAPublicKey | None: The key, None when the set does not hold it. The set stays as it was when the fetch
                fails, or when it is too soon for one.

        Raises:
            ProviderUnavailable: No fetch has worked in the last 24 h.
        """
        if kid not in self.keys or time.monotonic() - self.fetched_at > JWKS_FRESH_S:
            async with self.lock:
                await self._fetch(url)
        if time.monotonic() - self.fetched_at > JWKS_KEEP_S:
            raise ProviderUnavailable
        return self.keys.get(kid)

    async def _fetch(self, url: str) -> None:
        """Fetch the set again, unless that was tried a moment ago. Never raises. The caller holds the lock.

        A moment: 5 minutes after a fetch that worked, 15 s after one that failed.

        An unknown `kid` costs the provider nothing: whoever asks inside the gap gets the set as it is. So does whoever
        waited for the lock while someone else fetched.

        Only `key` calls it, under the lock, so one fetch at a time runs for each provider. The download itself goes to
        a thread with `asyncio.to_thread`, and a failure only leaves a warning in the log.

        Args:
            url (str): Where the provider publishes its key set.
        """
        now = time.monotonic()
        gap = JWKS_GAP_OK_S if self.tried_at == self.fetched_at else JWKS_GAP_FAILED_S
        if now - self.tried_at < gap:
            return
        self.tried_at = now
        try:
            self.keys = await asyncio.to_thread(_fetch_keys, url)
            self.fetched_at = now
        except Exception as error:  # network, TLS, size, JSON: the previous set stays, up to JWKS_KEEP_S
            log.warning("key set not fetched from %s: %s", url, type(error).__name__)


_ISSUERS = {
    "apple": ("https://appleid.apple.com",),
    "google": ("https://accounts.google.com", "accounts.google.com"),
}
_key_sets = {provider: KeySet() for provider in _ISSUERS}


def provider_audience(provider: str) -> str:
    """Return the `aud` this relay accepts in a provider's tokens.

    `auth_config` asks it to list Apple and Google among the providers, `_provider_sign_in` to answer 404 for a provider
    that is off, and `verify_id_token` to compare with the `aud` of a token. It reads the settings at every call, so a
    test that switches a provider on with `monkeypatch` is heard at once.

    Args:
        provider (str): 'apple' or 'google'.

    Returns:
        str: The audience, empty when that sign-in is off.
    """
    return config.APPLE_BUNDLE_ID if provider == "apple" else config.GOOGLE_CLIENT_ID


# ------------------------------------------------------------------------------ ID tokens

MAX_ID_TOKEN = 8 * 1024


class TokenRefused(Exception):
    """An ID token this relay does not accept. `code` is the API's: invalid_token | nonce_invalid."""

    def __init__(self, code: str) -> None:
        """Keep the code for the reply.

        `verify_id_token` and `verify_access_token` raise it, and `_provider_sign_in` and `supabase` catch it and send
        its `code` on in a 401. The app shows one sentence for both codes (`notVerified`), and the page one for
        `invalid_token`.

        Args:
            code (str): invalid_token | nonce_invalid.
        """
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class Identity:
    """Who a verified ID token speaks of."""

    provider: str
    subject: str  # the provider's stable user id
    email: str | None  # only an address the provider says it verified
    name: str | None  # the `name` claim (Google). Apple's token carries none.
    recovery: bool = False  # signed in with the link of a mail: whoever has the mailbox has the account (Supabase only)


def _json_object(part: str) -> dict | None:
    """Decode one part of a token.

    `verify_id_token` reads the header with it before the signature is checked, and the claims only after;
    `verify_access_token` reads the claims before the project has vouched, and believes nothing in them until then. A
    part that is not a JSON object ends as `invalid_token`, never as an error of the relay.

    Args:
        part (str): The base64url text between two dots.

    Returns:
        dict | None: None when it is not a JSON object.
    """
    raw = unb64url(part)
    try:
        value = json.loads(raw) if raw is not None else None
    except (ValueError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def _not_expired(exp: object) -> bool:
    """Say whether an expiry is still ahead.

    `verify_id_token` asks this once the signature, the issuer and the audience have held.
    `test_exp_has_a_minute_of_leeway` signs in with a token that ended 30 seconds before. A Supabase token is not looked
    at here: the project checks its expiry when the relay asks it.

    Args:
        exp (object): The `exp` claim as it came: anything but a finite number has expired.

    Returns:
        bool: True up to 60 s after it, for the clocks.
    """
    if isinstance(exp, bool) or not isinstance(exp, (int, float)):
        return False
    if isinstance(exp, float) and not math.isfinite(exp):
        return False
    return exp + 60 > time.time()  # 60 s of leeway for the clocks


async def verify_id_token(provider: str, token: str, nonce: str) -> Identity:
    """Check an Apple or Google ID token and spend the nonce it was asked for.

    The order matters: nothing in the token is believed before the signature, and the nonce is
    spent last, once everything else has held.

    `_provider_sign_in` calls this for `apple` and `google`, after it has read the body. Everything cheap comes first,
    then `KeySet.key`, which may wait for the provider's key set to be fetched on a thread; the signature next, and only
    then the claims, the nonce last. The nonce is compared before it is spent, so a token asked for with another nonce
    burns nothing; spending it makes the token good once, and the app needs a new nonce for its next try. An email
    counts only when the provider says it is verified, and `_identity_sign_in` never joins it to an account that has the
    address already.

    Args:
        provider (str): 'apple' or 'google'.
        token (str): The ID token the app got from the provider.
        nonce (str): The challenge this relay gave the app. The token carries its hash.

    Returns:
        Identity: Who signed in.

    Raises:
        TokenRefused: `nonce_invalid` when only the nonce does not hold, else `invalid_token`: anything else in the
            token, or a provider that is off.
        ProviderUnavailable: The provider's keys cannot be had right now.
    """
    invalid = TokenRefused("invalid_token")
    audience = provider_audience(provider)
    if not audience or len(token) > MAX_ID_TOKEN:
        raise invalid
    parts = token.split(".")
    if len(parts) != 3:
        raise invalid
    header, signature = _json_object(parts[0]), unb64url(parts[2])
    if header is None or not signature or unb64url(parts[1]) is None:
        raise invalid
    # RS256 and nothing else: no "none", no HMAC keyed with the public key. A key named by the
    # token itself (jwk, jku, x5c, x5u) is never read: only `kid`, looked up in the provider's set.
    if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str) or "crit" in header:
        raise invalid
    url = config.APPLE_JWKS_URL if provider == "apple" else config.GOOGLE_JWKS_URL
    key = await _key_sets[provider].key(url, header["kid"])
    if key is None:
        raise invalid
    try:
        key.verify(signature, f"{parts[0]}.{parts[1]}".encode("ascii"), padding.PKCS1v15(), hashes.SHA256())
    except InvalidSignature:
        raise invalid from None
    claims = _json_object(parts[1])
    if claims is None or claims.get("iss") not in _ISSUERS[provider]:
        raise invalid
    if not isinstance(claims.get("aud"), str) or claims["aud"] != audience:  # a list of audiences is refused
        raise invalid
    if not _not_expired(claims.get("exp")):
        raise invalid
    subject = claims.get("sub")
    if not isinstance(subject, str) or not subject:
        raise invalid
    claim = claims.get("nonce")
    if not isinstance(claim, str) or not hmac.compare_digest(
        claim.encode("utf-8", "surrogatepass"), nonce_hash(nonce).encode()
    ):
        raise TokenRefused("nonce_invalid")
    if not spend_challenge(nonce, "signin"):
        raise TokenRefused("nonce_invalid")
    verified = claims.get("email_verified")  # Apple sends the string, Google the boolean
    email = claims.get("email") if verified is True or verified == "true" else None
    name = claims.get("name")
    return Identity(
        provider,
        subject,
        clean_email(email) if isinstance(email, str) else None,
        clean_name(name) if isinstance(name, str) else None,
    )
