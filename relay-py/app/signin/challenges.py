"""Stateless challenges: the Apple / Google nonce, and what a passkey signs. Each is good once."""

from __future__ import annotations

import hashlib
import hmac
import secrets
import time

from .. import config
from .encoding import b64url, unb64url

CHALLENGE_TTL_S = 600

# ponytail: the spent set is in memory (one worker), so a restart lets a spent challenge be used
# once more until it expires, 10 minutes at most. A table in Postgres if that ever matters.
_spent: dict[bytes, int] = {}  # head of a spent challenge -> its expiry (unix seconds)


def _challenge_mac(purpose: str, head: bytes) -> bytes:
    """Sign a challenge, so that this relay recognises its own later without storing it.

    `new_challenge` signs each new challenge with this, and `_challenge_head` computes it again for one that comes back
    and compares the two: a MAC is a checksum that only the holder of `RELAY_SECRET` can make. That is how the relay
    knows its own challenges without a table. The purpose is part of what is signed, so a nonce for Apple cannot add a
    passkey, and a challenge made for one user cannot add a passkey to another.

    Args:
        purpose (str): What it is for: one made for a sign-in does not add a passkey.
        head (bytes): Its random bytes and its expiry.

    Returns:
        bytes: The first 16 bytes of an HMAC-SHA256.
    """
    message = b"challenge:" + purpose.encode() + b":" + head
    return hmac.new(config.RELAY_SECRET.encode(), message, hashlib.sha256).digest()[:16]


def new_challenge(purpose: str) -> str:
    """Make a stateless challenge: 16 random bytes, its expiry, and this relay's MAC over both and the purpose.

    `challenge` gives one out as the nonce of an Apple or Google sign-in, `passkey_options` for signing in with a
    passkey, and `new_passkey_options` for adding one. Nothing is written anywhere: the random part, the expiry and the
    MAC travel together, and come back from the app in the body of `apple` or `google`, or from the browser inside its
    client data. Ten minutes later its own expiry refuses it.

    Args:
        purpose (str): 'signin' (the Apple / Google nonce), 'passkey' (signing in with one), or
            'register:<user id hex>' (adding one).

    Returns:
        str: 54 characters of base64url.
    """
    head = secrets.token_bytes(16) + (int(time.time()) + CHALLENGE_TTL_S).to_bytes(8, "big")
    return b64url(head + _challenge_mac(purpose, head))


def _challenge_head(challenge: str, purpose: str) -> bytes | None:
    """Open a challenge, if it is good: from this relay, for this purpose, not expired, not spent.

    `challenge_ok` and `spend_challenge` both open a challenge here. The MAC is compared before the expiry inside is
    believed, and the spent ones are looked up last, in `_spent`. Everything happens in memory without a pause, so no
    other request can run in the middle.

    Args:
        challenge (str): The text that came back. Only the exact spelling that was issued counts.
        purpose (str): What it must have been made for.

    Returns:
        bytes | None: Its random bytes and expiry, which name it among the spent ones. None: not good.
    """
    raw = unb64url(challenge)
    if raw is None or len(raw) != 40 or b64url(raw) != challenge:  # one spelling per challenge
        return None
    head = raw[:24]
    if not hmac.compare_digest(raw[24:], _challenge_mac(purpose, head)):
        return None
    if int.from_bytes(head[16:], "big") <= time.time() or head in _spent:
        return None
    return head


def challenge_ok(challenge: str, purpose: str) -> bool:
    """Say whether a challenge is good: issued by this relay for this purpose, not expired, not spent. Spends nothing.

    In the relay only `passkey_client_data` calls this, as the first check of what a browser returned, to add a passkey
    or to sign in. The route spends the challenge later with `spend_challenge`, after other checks and a query; another
    request can spend it meanwhile, which is why spending looks once more.

    Args:
        challenge (str): The text that came back.
        purpose (str): What it must have been made for.

    Returns:
        bool: False for anything else.
    """
    return _challenge_head(challenge, purpose) is not None


def spend_challenge(challenge: str, purpose: str) -> bool:
    """Use a challenge up.

    Call it only when what the challenge protected has verified: a failed attempt must not burn it.

    `verify_id_token` calls it last, when the token holds everything else, and `passkey_login` and `add_passkey` once
    the passkey has verified. Opening and noting happen without a pause on the one event loop, so of two requests with
    the same challenge exactly one gets True. The second then hears `nonce_invalid` or `passkey_invalid`.

    Args:
        challenge (str): The text that came back.
        purpose (str): What it must have been made for.

    Returns:
        bool: True once for a good challenge, False from then on.
    """
    head = _challenge_head(challenge, purpose)
    return head is not None and spend(head, int.from_bytes(head[16:], "big"))


def spend(name: bytes, expiry: int) -> bool:
    """Note that something good once has been used.

    `spend_challenge` notes a challenge here, and `verify_access_token` the hash of a Supabase token, so both live in
    the one dict `_spent`. Each call also forgets what has expired, so the dict does not grow without end; a restart
    forgets everything, and then only the expiry protects. The check and the note follow each other without a pause on
    the event loop, where all requests take turns, so two requests cannot both get True.

    Args:
        name (bytes): What names it among the spent ones.
        expiry (int): Until when it would be accepted (unix seconds): it can be forgotten then.

    Returns:
        bool: True once, False from then on.
    """
    if name in _spent:
        return False
    now = time.time()
    for old in [spent for spent, until in _spent.items() if until <= now]:
        del _spent[old]
    _spent[name] = expiry
    return True


def nonce_hash(nonce: str) -> str:
    """Hash a nonce the way the app does before it hands it to Apple or Google.

    `verify_id_token` compares the `nonce` claim of an ID token with this, before it spends the nonce. The app computes
    the same with `SignInSupport.nonceHash` before it gives it to Apple or Google, who never see the nonce itself, and
    `test_nonce_hash_vector_shared_with_the_swift_tests` holds both sides to one value. The tests' stand-in for the
    providers uses this very function when it writes its claims (`make_claims`).

    Args:
        nonce (str): The challenge string, exactly as this relay sent it.

    Returns:
        str: Lowercase hex of SHA-256 over its UTF-8 bytes.
    """
    return hashlib.sha256(nonce.encode("utf-8", "surrogatepass")).hexdigest()
