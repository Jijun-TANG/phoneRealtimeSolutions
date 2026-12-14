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

    Args:
        challenge (str): The text that came back.
        purpose (str): What it must have been made for.

    Returns:
        bool: True once for a good challenge, False from then on.
    """
    head = _challenge_head(challenge, purpose)
    if head is None:
        return False
    now = time.time()
    for old in [spent for spent, expiry in _spent.items() if expiry <= now]:
        del _spent[old]
    _spent[head] = int.from_bytes(head[16:], "big")
    return True


def nonce_hash(nonce: str) -> str:
    """Hash a nonce the way the app does before it hands it to Apple or Google.

    Args:
        nonce (str): The challenge string, exactly as this relay sent it.

    Returns:
        str: Lowercase hex of SHA-256 over its UTF-8 bytes.
    """
    return hashlib.sha256(nonce.encode("utf-8", "surrogatepass")).hexdigest()
