"""Signing in with Apple or Google: the account it makes, the invite it needs, the email it may not take over."""

import re
import uuid

from app import store
from in_process import run

from .helpers import DROP, invite, me, new_email, new_password, one, refused, signed_in, signup, stored_code
from .identity_providers import KEY, OTHER_KEY, fresh_nonce, id_token, make_claims, sign_in_with


def test_google_creates_an_account_with_an_invite_then_just_signs_in(client, providers):
    """Only the first sign-in needs the invite: from then on Google's user id finds the account.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    email, subject = new_email(), "google-" + uuid.uuid4().hex

    def attempt(**extra):
        """Sign in as the same Google user, with a new nonce each time.

        Args:
            **extra (str | None): `invite_code`.

        Returns:
            httpx.Response: The reply, not checked.
        """
        nonce = fresh_nonce(client)
        claims = make_claims("google", nonce, sub=subject, email=email.upper(), name="  Grace Hopper ")
        return sign_in_with(client, "google", id_token(claims), nonce, **extra)

    refused(attempt(), 403, "invite_required")
    refused(attempt(invite_code=None), 403, "invite_required")  # null is "not sent"
    refused(attempt(invite_code="ZZZZZ-ZZZZZ"), 403, "invite_invalid")
    refused(attempt(invite_code=invite(client, ttl=-1)), 403, "invite_invalid")
    # a reset code is no invite
    refused(attempt(invite_code=stored_code(client, "reset", email=email)), 403, "invite_invalid")
    code = invite(client)
    user = signed_in(attempt(invite_code=code), created=True)  # 200, not 201: the route's one success status
    assert (
        user.account["email"] == email
        and user.account["name"] == "Grace Hopper"
        and user.account["methods"] == ["google"]
    )
    assert me(client, user.token).json() == user.account
    assert client.post("/v1/sessions", headers=user.headers, json={"device_label": "x"}).status_code == 201

    again = signed_in(attempt())  # known now: no invite, created false, the same account
    assert again.id == user.id and again.token == user.token
    assert signed_in(attempt(invite_code="ZZZZZ-ZZZZZ")).id == user.id  # an invite sent along is not even looked at
    other = "google-" + uuid.uuid4().hex
    nonce = fresh_nonce(client)
    spent = sign_in_with(client, "google", id_token(make_claims("google", nonce, sub=other)), nonce, invite_code=code)
    refused(spent, 403, "invite_invalid")  # one invite, one account
    row = one(client, "select name, password_hash, display_name from users where id = %s", (user.id,))
    assert re.fullmatch(r"acct-[0-9a-f]{8}", row["name"]) and row["name"] == f"acct-{uuid.UUID(user.id).hex[:8]}"
    assert row["password_hash"] is None and row["display_name"] == "Grace Hopper"


def test_apple_takes_the_name_from_the_app_and_the_email_only_when_verified(client, providers):
    """Apple's token carries no name, and an address it does not vouch for could be anyone's.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """

    def attempt(claims_changes, **extra):
        """Sign in as a new Apple user.

        Args:
            claims_changes (dict): Claims to replace. DROP leaves one out.
            **extra (str): `name` and `invite_code`, which the app sends beside the token.

        Returns:
            httpx.Response: The reply, not checked.
        """
        nonce = fresh_nonce(client)
        return sign_in_with(client, "apple", id_token(make_claims("apple", nonce, **claims_changes)), nonce, **extra)

    email = new_email()
    user = signed_in(attempt({"email": email}, name=" Alan Turing ", invite_code=invite(client)), created=True)
    assert (
        user.account["name"] == "Alan Turing"
        and user.account["email"] == email
        and user.account["methods"] == ["apple"]
    )

    # A name the relay cannot show is dropped, not a reason to fail a sign-in Apple will not repeat.
    odd = signed_in(attempt({}, name="evil\x1b[31m", invite_code=invite(client)), created=True)
    nameless = signed_in(attempt({}, invite_code=invite(client)), created=True)
    for account in (odd.account, nameless.account):
        assert re.fullmatch(r"acct-[0-9a-f]{8}", account["name"])  # no display name: users.name stands in

    # An email the provider does not vouch for is not used at all: not stored, not compared.
    for verified in (False, "false", "True", 1, None, DROP):
        loose = signed_in(
            attempt({"email": email, "email_verified": verified}, invite_code=invite(client)), created=True
        )
        assert loose.account["email"] is None and loose.id != user.id
    assert one(client, "select count(*) as n from users where email = %s", (email,))["n"] == 1


def test_an_email_that_already_has_an_account_is_not_linked(client, providers):
    """A matching address opens nobody's account: the sign-in is refused and the invite kept.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    owner = signup(client)
    code = invite(client)
    for provider in ("apple", "google"):
        nonce, subject = fresh_nonce(client), f"{provider}-{uuid.uuid4().hex}"
        token = id_token(make_claims(provider, nonce, sub=subject, email=owner.email))
        refused(sign_in_with(client, provider, token, nonce, invite_code=code), 409, "email_in_use")
        nonce = fresh_nonce(client)  # said even without an invite: the provider vouches that the address is theirs
        token = id_token(make_claims(provider, nonce, sub=subject, email=owner.email))
        refused(sign_in_with(client, provider, token, nonce), 409, "email_in_use")
        assert one(client, "select 1 as found from identities where subject = %s", (subject,)) is None
    assert me(client, owner.token).json()["methods"] == ["password"]  # nothing was added to the account
    # ... and the invite was not burned by the refusals
    nonce = fresh_nonce(client)
    signed_in(
        sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce, invite_code=code), created=True
    )


def test_an_invite_bound_to_an_email_only_makes_that_account(client, providers):
    """The address that counts is the one the provider vouches for, or the one typed at a sign-up.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    email = new_email()
    code = invite(client, email=email)

    def attempt(provider, **claims_changes):
        """Sign in as a new user with the bound invite.

        Args:
            provider (str): `apple` or `google`.
            **claims_changes (object): Claims to replace.

        Returns:
            httpx.Response: The reply, not checked.
        """
        nonce = fresh_nonce(client)
        return sign_in_with(
            client, provider, id_token(make_claims(provider, nonce, **claims_changes)), nonce, invite_code=code
        )

    refused(attempt("google"), 403, "invite_invalid")  # another address
    refused(attempt("apple", email=email, email_verified=False), 403, "invite_invalid")  # the address, not vouched for
    refused(
        client.post(
            "/v1/auth/email/signup",
            json={"email": new_email(), "password": new_password(), "name": "x", "invite_code": code},
        ),
        403,
        "invite_invalid",
    )
    assert signed_in(attempt("google", email=email), created=True).account["email"] == email


def test_a_disabled_account_is_told_so_only_after_the_provider_vouched(client, providers):
    """A forged token for the same user gets the answer of any forged token.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    subject = "google-" + uuid.uuid4().hex

    def attempt(key=KEY):
        """Sign in as the same Google user, with a new nonce and a new invite each time.

        Args:
            key (rsa.RSAPrivateKey): The key that signs the token.

        Returns:
            httpx.Response: The reply, not checked.
        """
        nonce = fresh_nonce(client)
        return sign_in_with(
            client,
            "google",
            id_token(make_claims("google", nonce, sub=subject), key=key),
            nonce,
            invite_code=invite(client),
        )

    user = signed_in(attempt(), created=True)
    name = one(client, "select name from users where id = %s", (user.id,))["name"]
    assert run(client, store.accounts.set_disabled, None, name, True)["id"] == uuid.UUID(user.id)
    refused(attempt(OTHER_KEY), 401, "invalid_token")  # without a valid token: nothing about the account
    refused(attempt(), 403, "account_disabled")
    run(client, store.accounts.set_disabled, None, name, False)
    assert signed_in(attempt()).id == user.id
