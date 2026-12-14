"""What a person types: emails, names and new passwords, in the form they are stored and compared in."""

from __future__ import annotations

import unicodedata


def clean_email(raw: str) -> str | None:
    """Strip and lower-case an email: the form it is stored and looked up in.

    Args:
        raw (str): What someone typed, or the address a provider gives.

    Returns:
        str | None: The email, None when it is not an address.
    """
    email = raw.strip().lower()
    local, _, domain = email.partition("@")
    if (
        len(email) > 254
        or not email.isprintable()
        or any(ch.isspace() for ch in email)
        or not local
        or not domain
        or "@" in domain
        or "." not in domain
    ):
        return None
    return email


def clean_name(raw: str) -> str | None:
    """Strip a display name and check it: 1 to 80 printable characters.

    Args:
        raw (str): What someone typed, or the name a provider gives.

    Returns:
        str | None: The name, None when it is not usable.
    """
    name = raw.strip()
    return name if 1 <= len(name) <= 80 and name.isprintable() else None


def nfkc(password: str) -> str:
    """Normalise a password before it is hashed or checked: one password, one byte string.

    Args:
        password (str): What someone typed.

    Returns:
        str: Its NFKC form.
    """
    return unicodedata.normalize("NFKC", password)


def new_password(raw: str, email: str | None) -> str | None:
    """Check a password someone wants to set.

    Args:
        raw (str): What they typed.
        email (str | None): Their email, normalised, which may not be the password. None: nothing to compare with.

    Returns:
        str | None: The password, normalised. None: under 8 or over 128 characters, or the email.
    """
    password = nfkc(raw)
    if not 8 <= len(password) <= 128 or (email is not None and password.lower() == email):
        return None
    return password
