"""Anyone may make an account: SIGN_UP=open, the default. The other account tests run with SIGN_UP=invite."""

import os
import subprocess
import sys
import uuid

import pytest

from app import config
from harness import RELAY_DIR

from .helpers import (
    SIGNUP,
    code_row,
    invite,
    login,
    me,
    new_email,
    refused,
    signed_in,
    signup_body,
)
from .identity_providers import fresh_nonce, id_token, make_claims, sign_in_with
from .supabase_project import supabase_user


@pytest.fixture(autouse=True)
def open_door(monkeypatch):
    """Let anyone make an account, for every test of this file.

    It runs by itself, through pytest, before every test of this file; the other account tests run with
    `SIGN_UP=invite`, which `RELAY_ENV` in `tests/harness.py` sets. The relay reads the setting at each request, so
    patching the module is enough, and `monkeypatch` closes the door again after the test.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets SIGN_UP for the length of the test.
    """
    monkeypatch.setattr(config, "SIGN_UP", "open")


def without_code(client, **changes) -> dict:
    """Write a sign-up that carries no invite code.

    `signup_body` makes a body with a fresh invite of its own, and this takes the field out again: the code stays unused
    in `auth_codes`. `test_anyone_makes_an_account_with_an_email` sends such a body to an open door,
    `test_with_supabase_an_address_is_not_taken_without_proof` and
    `test_a_code_that_is_missing_is_named_where_one_is_needed` to a door that wants a code.

    Args:
        client (TestClient): The relay, in process.
        **changes (str): Fields to replace.

    Returns:
        dict: The JSON body of route 4.
    """
    body = signup_body(client, **changes)
    del body["invite_code"]
    return body


def test_anyone_makes_an_account_with_an_email(client):
    """No code is asked for. One that is sent along is not looked at, good or bad, and stays good.

    `open_door` has opened the relay, and `/v1/auth/config` says so to the page and the app. A sign-up without a code
    makes the account, the login opens it, and a second sign-up with the same address meets `email_in_use`. Then the
    codes: none, an empty one, a wrong one and a good one are all ignored by `_invite_for`, since `needed` is False, and
    `code_row` shows that the good one was never used.

    Args:
        client (TestClient): The relay, in process.
    """
    assert client.get("/v1/auth/config").json()["signup"] == "open"
    body = without_code(client)
    user = signed_in(client.post(SIGNUP, json=body), 201, created=True)
    assert user.account["methods"] == ["password"] and me(client, user.token).json() == user.account
    assert signed_in(login(client, body["email"], body["password"])).id == user.id
    refused(client.post(SIGNUP, json=body), 409, "email_in_use")

    code = invite(client)
    for sent in (None, "", "ZZZZZ-ZZZZZ", code):
        signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=sent)), 201, created=True)
    assert code_row(client, code)["used_at"] is None


def test_anyone_makes_an_account_with_google_apple_or_supabase(client, providers, project):
    """The first sign-in makes the account, the next one finds it.

    `providers` and `project` have switched the three ways on, each played by a server on this machine, and `open_door`
    has opened the relay. Each way signs in twice: the first time `_identity_sign_in` makes the account without a code,
    the second time it finds the same account by its identity. For Apple and Google each round needs a fresh nonce from
    `fresh_nonce`, because a verified token spends its nonce; for Supabase each round needs a fresh token, because a
    token is good once.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        project (SupabaseProject): The Supabase project, played by a local server.
    """
    for provider in ("apple", "google"):
        subject, ids = f"{provider}-{uuid.uuid4().hex}", set()
        for created in (True, False):
            nonce = fresh_nonce(client)
            token = id_token(make_claims(provider, nonce, sub=subject))
            ids.add(signed_in(sign_in_with(client, provider, token, nonce), created=created).id)
        assert len(ids) == 1
    user, ids = supabase_user(), set()
    for created in (True, False):
        reply = client.post("/v1/auth/supabase", json={"access_token": project.sign_in(user)})
        ids.add(signed_in(reply, created=created).id)
    assert len(ids) == 1


def test_with_supabase_an_address_is_not_taken_without_proof(client, project):
    """There the address is confirmed, here it is not: without a code, route 4 is closed, and its owner gets in.

    `project` has switched Supabase on and `open_door` has opened the relay, and still `email_signup` asks for a code:
    without one, and with a wrong one, the address stays free. Then its owner comes through the project, which has
    confirmed it, and gets the account with that email. A sign-up with a good code from the Mac still works, as before.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The Supabase project, played by a local server.
    """
    email = new_email()
    refused(client.post(SIGNUP, json=without_code(client, email=email)), 403, "invite_required")
    refused(
        client.post(SIGNUP, json=signup_body(client, email=email, invite_code="ZZZZZ-ZZZZZ")), 403, "invite_invalid"
    )
    reply = client.post("/v1/auth/supabase", json={"access_token": project.sign_in(supabase_user(email=email))})
    assert signed_in(reply, created=True).email == email
    signed_in(client.post(SIGNUP, json=signup_body(client)), 201, created=True)  # with a code of the Mac, as before


def test_the_door_is_open_unless_the_setting_closes_it(monkeypatch):
    """No setting means open. A word that is neither of the two stops the relay: a typing mistake must not open it.

    For the default it starts a new Python process for each value, because the settings are read only when `config.py`
    is imported, and the environment of that process has `SIGN_UP` empty, `open` or `invite`. The wrong words are then
    put on the module of this process and must make `config.check` stop, as it would stop the relay at its start.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets one wrong value after the other.
    """
    for setting, means in (("", "open"), ("open", "open"), ("invite", "invite")):
        shown = subprocess.run(
            [sys.executable, "-c", "from app import config; config.check(); print(config.SIGN_UP)"],
            cwd=RELAY_DIR,
            env={**os.environ, "SIGN_UP": setting},
            capture_output=True,
            text=True,
            timeout=60,
        )
        assert shown.stdout.strip() == means, shown.stderr
    for bad in ("invit", "closed", "OPEN", "open "):
        monkeypatch.setattr(config, "SIGN_UP", bad)
        with pytest.raises(SystemExit, match="SIGN_UP"):
            config.check()


def test_an_open_door_never_shows_everybody_s_questions(monkeypatch):
    """Practice on the questions of all users is for a relay whose people were chosen.

    `open_door` has set `SIGN_UP=open`, and the test adds `PRACTICE_SCOPE=all`: `config.check` must stop, since every
    stranger with an account would then practise on the questions of all users. With `SIGN_UP=invite` the same scope
    passes. The check runs here on patched settings; when a real relay starts, `lifespan` calls it.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets the two settings.
    """
    monkeypatch.setattr(config, "PRACTICE_SCOPE", "all")
    with pytest.raises(SystemExit, match="PRACTICE_SCOPE"):
        config.check()
    monkeypatch.setattr(config, "SIGN_UP", "invite")
    config.check()


def test_a_code_that_is_missing_is_named_where_one_is_needed(client, monkeypatch):
    """With SIGN_UP=invite a sign-up without a code is told what is missing, not that its body cannot be read.

    The test closes the door again with `monkeypatch`, over what `open_door` did. A body without `invite_code`, and one
    with null, both get `invite_required` from `_invite_for`, because `read_fields` reads a missing optional field as
    None; an empty code is a code, and gets `invite_invalid`. The app and the page then ask for the code, instead of
    saying that the body cannot be read.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Closes the door again.
    """
    monkeypatch.setattr(config, "SIGN_UP", "invite")
    assert client.get("/v1/auth/config").json()["signup"] == "invite"
    body = without_code(client)
    refused(client.post(SIGNUP, json=body), 403, "invite_required")
    refused(client.post(SIGNUP, json=body | {"invite_code": None}), 403, "invite_required")
    refused(client.post(SIGNUP, json=body | {"invite_code": ""}), 403, "invite_invalid")
