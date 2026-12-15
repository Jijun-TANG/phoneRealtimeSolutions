"""What a person types: emails, names and new passwords, in the form they are stored and compared in."""

from __future__ import annotations

import unicodedata


def clean_email(raw: str) -> str | None:
    """Strip and lower-case an email: the form it is stored and looked up in.

    The routes of `auth.py` read every typed address through this before a lookup, `verify_id_token` and
    `verify_access_token` the addresses that providers give, and `app.account` what is typed on the Mac. The address is
    stored in this form (`users.email`), and `gate` counts guesses under it, so every spelling of one address meets the
    same account and the same count. The app's `SignInRules.email` applies the same rules before it sends, so a typing
    mistake costs no round trip.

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

    `email_signup` and `rename` check a typed name with it, `add_passkey` the name of a passkey, and
    `_identity_sign_in`, `verify_id_token` and `verify_access_token` what a provider says, so no display name can carry
    a control character to the page, the app or the terminal. The app's `SignInRules.name` and the `maxlength` of the
    page's fields hold to the same limits.

    Args:
        raw (str): What someone typed, or the name a provider gives.

    Returns:
        str | None: The name, None when it is not usable.
    """
    name = raw.strip()
    return name if 1 <= len(name) <= 80 and name.isprintable() else None


def nfkc(password: str) -> str:
    """Normalise a password before it is hashed or checked: one password, one byte string.

    `new_password` uses it when a password is set, and `check_password` in `routes/accounts/common.py` when one is typed
    to sign in, so both sides hash the same bytes. The app counts the length of a new password in the same form
    (`precomposedStringWithCompatibilityMapping`).

    Args:
        password (str): What someone typed.

    Returns:
        str: Its NFKC form.
    """
    return unicodedata.normalize("NFKC", password)


def new_password(raw: str, email: str | None) -> str | None:
    """Check a password someone wants to set.

    `email_signup`, `email_reset` and `change_password` call this early among their checks, before a hash or a code is
    spent, and raise `weak_password` on a None. What comes back is what gets hashed. `SignInRules.passwordProblem` in
    the app checks the same three limits before it sends.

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
