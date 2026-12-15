"""Signing in through a Supabase project: its access token is traded once for the relay's own token.

The project is a stand-in in this process (supabase_project.py), asked for GET /user. Nothing here checks a
signature: the relay leaves that to the project, by asking it.
"""

import threading
import time
import uuid

import pytest

from app import config, signin, store
from in_process import run

from .helpers import (
    DROP,
    LOG,
    SECRETS,
    app_code,
    cli,
    exchange,
    invite,
    me,
    new_email,
    one,
    refused,
    signed_in,
    signup,
    stored_code,
)
from .supabase_project import supabase_user

SUPABASE = "/v1/auth/supabase"


def trade(client, token: str, **extra):
    """Bring an access token to route 20.

    Every test of this file brings its tokens to the relay this way, as the page's `enter` does after a sign-in at the
    project. The request goes through the whole app in this process, `supabase` and `verify_access_token` included, and
    the relay's question goes over HTTP to the stand-in behind `project`. The reply comes back unchecked, for
    `signed_in` or `refused`.

    Args:
        client (TestClient): The relay, in process.
        token (str): The access token, good or bad.
        **extra (str | None): `invite_code`.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(SUPABASE, json={"access_token": token, **extra})


def newcomer(client, project, **changes):
    """Make an account through the project.

    Tests that need an account made through the project start with this: `supabase_user` writes the person,
    `project.sign_in` opens a session, and `trade` brings the token with a fresh invite, since these tests run with
    `SIGN_UP=invite`. `signed_in` checks that the account is new. The user comes back too, so that the test can sign in
    as the same person again.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        **changes (object): Fields of the user to replace.

    Returns:
        tuple[dict, SimpleNamespace]: The user at the project, and the same one at the relay.
    """
    user = supabase_user(**changes)
    return user, signed_in(trade(client, project.sign_in(user), invite_code=invite(client)), created=True)


def test_without_the_setting_nothing_is_there(client, project, monkeypatch):
    """Off, the sign-in screen is told nothing of it and the route is closed. On, the page learns where to sign in.

    `project` has switched Supabase on, so `/v1/auth/config` first names the project, its key and the page's address,
    which the page reads to draw its buttons. Then the test empties `SUPABASE_AUTH_URL` with `monkeypatch`: the answer
    lists email and passkey only, and `supabase` answers 404 without asking the project, which `asked` proves.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        monkeypatch (pytest.MonkeyPatch): Empties SUPABASE_AUTH_URL.
    """
    off = {"providers": ["email", "passkey"], "google_client_id": None, "signup": "invite"}
    assert client.get("/v1/auth/config").json() == {
        **off,
        "providers": ["email", "passkey", "supabase"],
        "supabase_url": project.url,
        "supabase_key": project.KEY,
        "page_url": config.PUBLIC_URL,
    }
    monkeypatch.setattr(config, "SUPABASE_AUTH_URL", "")
    assert client.get("/v1/auth/config").json() == off
    refused(trade(client, project.sign_in(supabase_user()), invite_code=invite(client)), 404, "provider_disabled")
    assert project.asked == 0


def test_the_first_sign_in_needs_an_invite_and_the_next_ones_find_the_account(client, project):
    """A token is used up even when the answer is "an invite, please": the page refreshes its session and comes back.

    `project` has switched Supabase on, and this file runs with `SIGN_UP=invite`. A first token without a code gets
    `invite_required` and is spent all the same, so the next request needs a new token; a wrong code and a reset code
    get `invite_invalid`. With a good code the account is made, its email cleaned and its name taken from
    `user_metadata`, and its token opens a session. A second sign-in finds the account by its identity without a code,
    and the command line and the page both have a word for this way in. The code, used once, makes no second account.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    user = supabase_user(email="  " + new_email().upper(), user_metadata={"name": "  Grace Hopper "})
    first = project.sign_in(user)
    refused(trade(client, first), 403, "invite_required")
    refused(trade(client, first, invite_code=invite(client)), 401, "invalid_token")  # the same token: used up
    refused(trade(client, project.sign_in(user), invite_code="ZZZZZ-ZZZZZ"), 403, "invite_invalid")
    reset_code = stored_code(client, "reset", email=user["email"].strip().lower())
    refused(trade(client, project.sign_in(user), invite_code=reset_code), 403, "invite_invalid")

    code = invite(client)
    made = signed_in(trade(client, project.sign_in(user), invite_code=code), created=True)
    assert made.account["email"] == user["email"].strip().lower() and made.account["name"] == "Grace Hopper"
    assert made.account["methods"] == ["supabase"] and me(client, made.token).json() == made.account
    assert client.post("/v1/sessions", headers=made.headers, json={"device_label": "x"}).status_code == 201

    again = signed_in(trade(client, project.sign_in(user)))  # known now: no invite, the same account
    assert again.id == made.id and again.token == made.token
    assert "sign-in=supabase  active" in cli("list").stdout
    assert client.get("/").text.count("method_supabase:") == 2  # the page has a word for it, in both languages
    refused(trade(client, project.sign_in(supabase_user()), invite_code=code), 403, "invite_invalid")  # one account


def test_an_email_the_project_has_not_confirmed_is_not_used(client, project):
    """It could be anyone's. What the user wrote about itself (`user_metadata`) proves nothing either.

    An account with a password owns the address on the relay. Users of the project who claim that address, unconfirmed
    or with an empty one, still get accounts of their own, without an email and with the `acct-` name in place of a name
    that cannot be shown. An invite bound to the address cannot be used by one of them either.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    owner = signup(client)
    claimed = {"email": owner.email, "email_verified": True, "name": "evil\x1b[31m"}
    for unconfirmed in ({"email_confirmed_at": None}, {"email": "", "email_confirmed_at": None}, {"email": ""}):
        _, made = newcomer(client, project, **{"email": owner.email, "user_metadata": claimed, **unconfirmed})
        assert made.account["email"] is None and made.id != owner.id and made.account["name"].startswith("acct-")
    bound = invite(client, email=owner.email)
    user = supabase_user(email=owner.email, email_confirmed_at=None)
    refused(trade(client, project.sign_in(user), invite_code=bound), 403, "invite_invalid")


def test_the_email_of_a_local_account_opens_nothing(client, project):
    """Nothing is linked by email: the sign-in is refused, the invite kept, the account left as it was.

    An account made with a password comes first; then the same address arrives through the project, with a code and
    without. `_identity_sign_in` looks for the address before it looks at the code, so both get `email_in_use` and the
    code is not used. The account keeps its one way in, no identity row is written, and the same code then makes
    somebody else's account.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    owner, code = signup(client), invite(client)
    user = supabase_user(email=owner.email)
    refused(trade(client, project.sign_in(user), invite_code=code), 409, "email_in_use")
    refused(trade(client, project.sign_in(user)), 409, "email_in_use")
    assert me(client, owner.token).json()["methods"] == ["password"]
    assert one(client, "select 1 as found from identities where subject = %s", (user["id"],)) is None
    signed_in(trade(client, project.sign_in(supabase_user()), invite_code=code), created=True)


@pytest.mark.parametrize(
    "user, claims",
    [
        ({"is_anonymous": True}, {}),
        ({"is_anonymous": None}, {}),
        ({"role": "service_role"}, {}),
        ({"role": ""}, {}),
        ({}, {"iat": time.time}),  # not a whole number
        ({}, {"iat": DROP}),
        ({}, {"iat": lambda: int(time.time()) - 301}),  # older than five minutes
        ({}, {"iat": lambda: int(time.time()) + 120}),
        ({}, {"sub": "someone-else"}),
        ({}, {"sub": DROP}),
        (
            {},
            {"client_id": "9a8b7c6d-5e4f-3a2b-1c0d-9e8f7a6b5c4d"},
        ),  # given to another app that signs in with the project
    ],
)
def test_a_token_the_project_vouches_for_can_still_be_refused(client, project, user, claims):
    """Someone anonymous, another role, a token too old or not made for this app.

    Each case changes one thing, in the user that `who` will give or in the claims of the token, and everything else is
    as a real project writes it. The project says yes to every one of them; the refusal comes from the checks of
    `verify_access_token`, before the question or after the answer. The last line uses the same invite with a good
    token, so the refusal did not use the code and nothing but the changed field was wrong.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        user (dict): What is wrong with the user.
        claims (dict): What is wrong with the token. A function is called when the test runs.
    """
    claims = {name: value() if callable(value) else value for name, value in claims.items()}
    code = invite(client)
    refused(trade(client, project.sign_in(supabase_user(**user), **claims), invite_code=code), 401, "invalid_token")
    signed_in(trade(client, project.sign_in(supabase_user()), invite_code=code), created=True)  # only that was wrong


def test_a_token_the_project_refuses_or_never_made(client, project):
    """Signed out, banned, deleted, forged: the project says 401 or 403. What is no token is not even asked about.

    The project's 401 and 403 become `invalid_token`, and so does a token it never gave out. Text that cannot be a token
    is refused before the question, which `asked` proves by not moving. The token that the project refused at first then
    signs in, since a refusal does not spend it.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    _, made = newcomer(client, project)
    token = project.sign_in(supabase_user())
    for project.status in (401, 403):
        refused(trade(client, token, invite_code=invite(client)), 401, "invalid_token")
    project.status = 0
    for forged in (token[:-4] + "AAAA", made.token + ".x"):
        refused(trade(client, forged), 401, "invalid_token")
    asked = project.asked
    for garbage in ("", "x", "a.b", "..", "a.b.c.d", "é.b.c", "x" * 9000, token + "\n", token.replace(".", " ", 1)):
        refused(trade(client, garbage), 401, "invalid_token")
    assert project.asked == asked
    signed_in(trade(client, token, invite_code=invite(client)), created=True)  # a refusal has not used it up


def test_a_token_is_good_once(client, project):
    """Whoever picks it up after the app has nothing. Neither does one who changes the signature to its twin.

    `newcomer` makes the account; the next token signs in once and is refused the second time. The twin keeps the header
    and the claims and changes only the signature, and the project says yes to it too; `verify_access_token` spends the
    hash of the first two parts, so the twin counts as spent.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    user, _ = newcomer(client, project)
    token = project.sign_in(user)
    signed_in(trade(client, token))
    refused(trade(client, token), 401, "invalid_token")
    twin = token.rpartition(".")[0] + ".AAAA"  # ES256: for every signature there is a second one that verifies
    project.users[twin] = user
    refused(trade(client, twin), 401, "invalid_token")


def test_a_project_that_does_not_answer_is_no_refusal(client, project, monkeypatch):
    """Down, silent or talking nonsense: 503 within the time limit, and the same token works once it is back.

    `newcomer` makes the account, and one token is kept for the whole test. The stand-in answers with errors, then with
    bodies that are no user, then stays silent behind `reachable` while `ASK_TIMEOUT_S` is lowered, and last the relay
    is pointed at a port where nobody listens: each time `supabase` answers 503 within the time limit. None of this
    spends the token, so it still signs in at the end.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        monkeypatch (pytest.MonkeyPatch): Shortens the time limit, and points the relay at a closed port.
    """
    user, _ = newcomer(client, project)
    token = project.sign_in(user)
    for project.status in (500, 429, 404):
        refused(trade(client, token), 503, "provider_unavailable")
    project.status = 200
    for project.body in (b"<html>", b"[]", b"null", b"", b'{"id": "\xff"}'):
        refused(trade(client, token), 503, "provider_unavailable")
    project.status, project.body = 0, None
    with monkeypatch.context() as patch:
        patch.setattr(signin.supabase, "ASK_TIMEOUT_S", 0.3)
        project.reachable.clear()
        started = time.monotonic()
        refused(trade(client, token), 503, "provider_unavailable")
        assert time.monotonic() - started < 2
        project.reachable.set()
        patch.setattr(config, "SUPABASE_AUTH_URL", "http://127.0.0.1:9/auth/v1")  # nobody listens there
        refused(trade(client, token), 503, "provider_unavailable")
    signed_in(trade(client, token))


def test_only_so_many_questions_to_the_project_at_once(client, project, monkeypatch):
    """Each one holds a thread for up to 5 seconds: a flood of made-up tokens is told `busy`, and room comes back.

    `MAX_ASKING` is lowered to two, and the project keeps both questions waiting behind `reachable`. Two threads of the
    test send them, and the test waits until `asked` shows that both have arrived; a third request then gets `busy` at
    once, without a question. Once the project answers, both waiting requests end with 403, since they brought no
    invite, `_asking` is back at zero, and a new sign-in works.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        monkeypatch (pytest.MonkeyPatch): Lets two questions through instead of eight.
    """
    monkeypatch.setattr(signin.supabase, "MAX_ASKING", 2)
    replies, asked = [], project.asked
    project.reachable.clear()
    waiting = [
        threading.Thread(target=lambda: replies.append(trade(client, project.sign_in(supabase_user())).status_code))
        for _ in range(2)
    ]
    for request in waiting:
        request.start()
    while project.asked < asked + 2:
        time.sleep(0.01)
    busy = refused(trade(client, project.sign_in(supabase_user())), 429, "busy")
    assert busy.headers["retry-after"] == "2" and project.asked == asked + 2
    project.reachable.set()
    for request in waiting:
        request.join(10)
    assert replies == [403, 403] and signin.supabase._asking == 0  # no invite, and room again
    signed_in(trade(client, project.sign_in(supabase_user()), invite_code=invite(client)), created=True)


@pytest.mark.parametrize(
    "changes",
    [
        {"factors": [{"id": "f-1", "factor_type": "totp", "status": "verified"}]},
        {"identities": [{"provider": "email", "identity_data": {"email_verified": False}}]},
        {"identities": [{"provider": "email", "identity_data": {}}]},
    ],
)
def test_who_the_relay_cannot_be_sure_of_is_refused(client, project, changes):
    """A second factor, or an email account whose address nobody confirmed ("Confirm email" off in the project).

    A thief with a second factor would survive the owner's reset; an address nobody confirmed could be anybody's.

    Each case is a user the project vouches for, with one thing that `verify_access_token` refuses after the answer: a
    verified second factor, or an email identity whose address was not confirmed. The refusal does not use the code, so
    the same one then makes the account of a user whose second factor was begun and never verified.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        changes (dict): What is wrong with the user.
    """
    code = invite(client)
    refused(trade(client, project.sign_in(supabase_user(**changes)), invite_code=code), 401, "invalid_token")
    unverified = {"factors": [{"id": "f-2", "factor_type": "totp", "status": "unverified"}]}  # begun, never finished
    signed_in(trade(client, project.sign_in(supabase_user(**unverified)), invite_code=code), created=True)


def test_a_disabled_account_stays_out(client, project):
    """The switch on the Mac wins over the project, which knows nothing of it.

    `newcomer` makes the account, and `store.accounts.set_disabled` disables it as `app.account disable` would, called
    through `run` on the app's event loop. The project knows nothing of it and vouches for the next token; `signed_in`
    refuses, after the identity was proven. Enabled again, the same account signs in.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    user, made = newcomer(client, project)
    name = one(client, "select name from users where id = %s", (made.id,))["name"]
    run(client, store.accounts.set_disabled, None, name, True)
    refused(trade(client, project.sign_in(user)), 403, "account_disabled")
    run(client, store.accounts.set_disabled, None, name, False)
    assert signed_in(trade(client, project.sign_in(user))).id == made.id


@pytest.mark.parametrize("method", [{"method": "otp", "timestamp": 1765620000}, {"method": "recovery"}, "recovery"])
def test_a_password_reset_at_the_project_ends_the_tokens_given_out_before(client, project, method):
    """Whoever had the old password may hold a relay token or a QR code: both die, and the new token works.

    `newcomer` makes the account, and an app code is made with its token, as for a QR code on a screen. An ordinary
    sign-in at the project gives back the same token; one whose `amr` names `otp` or `recovery`, in either of the forms
    the project writes, raises the version: the old token is refused, the new one works, and the app code is dead. Odd
    `amr` values, or none, end nothing and keep the new token.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
        method (dict | str): How the token says that the session began with the link of a mail.
    """
    user, before = newcomer(client, project)
    code = app_code(client, before.headers)["code"]
    assert signed_in(trade(client, project.sign_in(user))).token == before.token  # an ordinary sign-in ends nothing
    after = signed_in(trade(client, project.sign_in(user, amr=[{"method": "password"}, method])))
    assert after.id == before.id and after.token != before.token
    assert me(client, before.token).status_code == 401 and me(client, after.token).status_code == 200
    refused(exchange(client, code), 403, "code_invalid")
    for odd in (
        None,
        5,
        "recovery",
        [None, 5, ["recovery"], {"method": "password"}],
    ):  # no list of methods, or not in it
        assert signed_in(trade(client, project.sign_in(user, amr=odd))).token == after.token


def test_the_same_token_twice_at_once_signs_in_once(client, project):
    """Two requests that wait for the project together: one gets the relay token.

    `newcomer` makes the account, and one more token is opened. Two threads of the test send that token at once while
    the project holds both questions behind `reachable`, so both get past the free checks and wait. Once the project
    answers, `spend` lets exactly one of them through: one 200, one 401.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    user, _ = newcomer(client, project)
    token, replies, asked = project.sign_in(user), [], project.asked
    project.reachable.clear()
    both = [threading.Thread(target=lambda: replies.append(trade(client, token).status_code)) for _ in range(2)]
    for request in both:
        request.start()
    while project.asked < asked + 2:
        time.sleep(0.01)
    project.reachable.set()
    for request in both:
        request.join(10)
    assert sorted(replies) == [200, 401]


def test_settings_that_cannot_be_right_stop_the_relay(monkeypatch):
    """Whoever answers at the address decides who signs in, and /v1/auth/config tells the key to everyone.

    The test puts each value on the module and calls `config.check`, as the relay does at its start. The good addresses
    include this machine on a port, the form the stand-in uses; the bad ones are another scheme, another path, a user
    name, a new line, and a host that only begins like `127.0.0.1`. A key that is not a publishable one must stop it
    too, and the message must not repeat the key, since a secret key there would end up in a terminal or a log.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets one wrong value after the other.
    """
    url, key = "https://abcdefghijklmnopqrst.supabase.co/auth/v1", "sb_publishable_abcDEF-123_456"
    monkeypatch.setattr(config, "SUPABASE_KEY", key)
    for good in (url, "http://127.0.0.1:54321/auth/v1", "http://localhost:54321/auth/v1", ""):
        monkeypatch.setattr(config, "SUPABASE_AUTH_URL", good)
        config.check()
    for bad in (
        url.replace("https", "http"),
        url.removesuffix("/auth/v1"),
        url + "/user",
        url + "\n",
        "https://user@evil.example/auth/v1",
        "http://127.0.0.1.evil.example:80/auth/v1",
        "ftp://abc.supabase.co/auth/v1",
    ):
        monkeypatch.setattr(config, "SUPABASE_AUTH_URL", bad)
        with pytest.raises(SystemExit, match="SUPABASE_AUTH_URL"):
            config.check()
    monkeypatch.setattr(config, "SUPABASE_AUTH_URL", url)
    for bad in ("", "sb_secret_abcDEF-123_456", "eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.x", key + "\n"):
        monkeypatch.setattr(config, "SUPABASE_KEY", bad)
        with pytest.raises(SystemExit, match="SUPABASE_KEY") as stopped:
            config.check()
        assert not bad or bad not in str(stopped.value)


def test_the_log_says_who_and_never_with_what(client, project):
    """One line per sign-in with the route, the status and the relay's own id. test_log.py reads the rest of the log.

    `log_of_the_run` has collected every line of the run in `LOG`. After a sign-in, a token too old and a project that
    fails, the line of `handler` names the route, the status and the relay's own id, or `-` before anybody is known. The
    email of the project's user is among `SECRETS` and in no line, and neither is the project's id of the user.

    Args:
        client (TestClient): The relay, in process.
        project (SupabaseProject): The project, played by a local server.
    """
    user, made = newcomer(client, project)
    refused(trade(client, project.sign_in(user, iat=1)), 401, "invalid_token")
    project.status = 500
    refused(trade(client, project.sign_in(user)), 503, "provider_unavailable")
    text = "\n".join(LOG)
    assert f"INFO relay.accounts auth route=supabase status=200 user={made.id}" in LOG
    assert "INFO relay.accounts auth route=supabase status=401 user=- code=invalid_token" in LOG
    assert user["email"] in SECRETS and not [value for value in SECRETS if value and value in text]
    assert uuid.UUID(user["id"]) and user["id"] not in text
