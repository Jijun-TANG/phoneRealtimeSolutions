"""One-time codes: the ones a person types (invite, reset) and the ones that sign the app in."""

from __future__ import annotations

import hashlib
import hmac
import re
import secrets

from .encoding import b64url, unb64url

# ------------------------------------------------------------------- invite and reset codes

_CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def new_code() -> str:
    """Make an invite or reset code: 10 characters of Crockford base32 (50 bits).

    Returns:
        str: The code as it is shown, XXXXX-XXXXX.
    """
    code = "".join(secrets.choice(_CROCKFORD) for _ in range(10))
    return f"{code[:5]}-{code[5:]}"


def normalize_code(typed: str) -> str:
    """Bring a typed code back to what was issued: case, dashes and spaces do not count, O is 0, I and L are 1.

    Args:
        typed (str): What someone typed.

    Returns:
        str: The form that is hashed.
    """
    return re.sub(r"[\s-]", "", typed.upper()).translate(str.maketrans("OIL", "011"))


def hash_code(code: str) -> str:
    """Hash a code: the database never holds one in clear.

    Args:
        code (str): The code exactly as given. Normalise a typed one first.

    Returns:
        str: SHA-256 in hex.
    """
    return hashlib.sha256(code.encode("utf-8", "surrogatepass")).hexdigest()


# ------------------------------------------------------------------------------- app codes

APP_CODE_TTL_S, APP_CODE_PKCE_TTL_S = 120, 60  # the QR code on the page; the app's web sign-in sheet


def new_app_code() -> str:
    """Make a one-time code that carries a sign-in to the app.

    Case matters: hash it as it is, never through normalize_code.

    Returns:
        str: 43 characters, 256 bits.
    """
    return secrets.token_urlsafe(32)


def pkce_challenge_ok(challenge: str) -> bool:
    """Say whether this is a PKCE S256 challenge: the base64url of 32 bytes.

    Args:
        challenge (str): What the app sent when it asked for a code.

    Returns:
        bool: False for any other text, and for a second spelling of the same bytes.
    """
    raw = unb64url(challenge)
    return raw is not None and len(raw) == 32 and b64url(raw) == challenge


def pkce_ok(verifier: str | None, challenge: str | None) -> bool:
    """Check a PKCE verifier (RFC 7636, S256): base64url(SHA-256(verifier)) is the challenge the code was made for.

    Args:
        verifier (str | None): What the app sends with the code.
        challenge (str | None): What is stored with the code. None (the QR code): no verifier is needed.

    Returns:
        bool: Whether the code may be exchanged.
    """
    if challenge is None:
        return True
    if verifier is None:
        return False
    made = b64url(hashlib.sha256(verifier.encode("utf-8", "surrogatepass")).digest())
    return hmac.compare_digest(made.encode(), challenge.encode())
