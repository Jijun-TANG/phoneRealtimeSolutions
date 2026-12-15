"""base64url without padding, the spelling of challenges, ID tokens, passkeys and PKCE."""

from __future__ import annotations

import base64
import re


def b64url(data: bytes) -> str:
    """Encode bytes as base64url without padding.

    Whatever the relay hands out in this spelling is written here: challenges, the user handle of a passkey, PKCE
    challenges, and the credential id it compares. The page and the app write the same spelling for what they send back
    (`toB64` on the page, `base64URL` in the app).

    Args:
        data (bytes): Any bytes.

    Returns:
        str: Letters, digits, `-` and `_`.
    """
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def unb64url(text: str) -> bytes | None:
    """Decode strict base64url without padding. Python's decoder skips the characters it does not know.

    Not strict about the spare bits of the last character: a caller that needs one spelling encodes again and compares.

    Everything that arrives in this spelling passes here before it is believed: the passkeys of the browser, the ID
    tokens and key sets of Apple and Google, the access tokens of Supabase, and the PKCE challenge of the app.
    `_challenge_head` and `pkce_challenge_ok` encode the bytes once more and compare, for the one spelling they accept.

    Args:
        text (str): What a client or a provider sent. A value that is not text is refused too.

    Returns:
        bytes | None: The bytes, none at all for an empty text. None: it is not base64url.
    """
    if not isinstance(text, str) or len(text) % 4 == 1 or not re.fullmatch(r"[A-Za-z0-9_-]*", text):
        return None
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))
