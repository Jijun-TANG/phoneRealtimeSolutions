"""The short-lived codes that carry a sign-in from the page to the phone: the QR code and the app's sign-in sheet."""

import asyncio
import hashlib
import re
import uuid
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import parse_qs, urlsplit

import qrcode
import qrcode.image.svg

from app import config, signin, store
from in_process import run

from .helpers import (
    APP_CODE,
    DROP,
    LOG,
    RFC7636_CHALLENGE,
    RFC7636_VERIFIER,
    ROTATE,
    app_code,
    auth_headers,
    b64url,
    bearer,
    change_password,
    delete_account,
    exchange,
    login,
    me,
    new_password,
    one,
    refused,
    reset,
    signed_in,
    signup,
    stored_code,
)


def app_code_row(client, code: str) -> dict | None:
    """Look up an app code by its hash. It is hashed as it is: unlike a typed code, its case counts.

    The tests of this file ask for the row around an exchange: an empty `used_at` means that nobody has used the code,
    and no row at all means that it went with its account. They also read here how long a code lives and which challenge
    it was made for. The answer comes from the database, through `one`, and not from a reply of the relay, so it shows
    what was really stored.

    Args:
        client (TestClient): The relay, in process.
        code (str): The code.

    Returns:
        dict | None: The whole row, and `ttl`, the seconds it was made for. None when it is not stored.
    """
    return one(
        client,
        "select *, extract(epoch from expires_at - created_at) as ttl from auth_codes where code_hash = %s",
        (hashlib.sha256(code.encode()).hexdigest(),),
    )


def test_pkce_vector_shared_with_the_swift_tests():
    """RFC 7636, appendix B: the same pair is in the app's tests, so relay and app agree on S256.

    No relay is needed: the functions of `signin.codes` are called directly. PKCE ties a code to the app that asked for
    it: the app first sends a hash, the challenge, and later the text behind it, the verifier. The route that makes a
    code asks `pkce_challenge_ok`, the one that exchanges it asks `pkce_ok`, and both are given near misses here. The
    app's own copy of the pair is in `SignInSupportTests`.
    """
    assert b64url(hashlib.sha256(RFC7636_VERIFIER.encode()).digest()) == RFC7636_CHALLENGE
    assert signin.codes.pkce_ok(RFC7636_VERIFIER, RFC7636_CHALLENGE) is True
    for verifier in (
        None,
        "",
        RFC7636_VERIFIER + "x",
        RFC7636_VERIFIER[:-1],
        RFC7636_CHALLENGE,
        RFC7636_VERIFIER.lower(),
    ):
        assert signin.codes.pkce_ok(verifier, RFC7636_CHALLENGE) is False, verifier
    # a code made without a challenge asks for none
    assert signin.codes.pkce_ok(None, None) and signin.codes.pkce_ok("anything", None)
    assert signin.codes.pkce_challenge_ok(RFC7636_CHALLENGE)
    for challenge in (
        "",
        RFC7636_CHALLENGE[:-1],
        RFC7636_CHALLENGE + "A",
        RFC7636_CHALLENGE[:-1] + "N",  # N: spare bits set
        RFC7636_CHALLENGE.replace("-", "+"),
        RFC7636_CHALLENGE + "=",
        "é" * 43,
        " " + RFC7636_CHALLENGE[1:],
    ):
        assert not signin.codes.pkce_challenge_ok(challenge), challenge
    assert len(signin.codes.new_app_code()) == 43 and signin.codes.new_app_code() != signin.codes.new_app_code()


def test_the_qr_code_carries_one_sign_in_to_the_phone(client, monkeypatch):
    """The link names the relay by PUBLIC_URL, the code is stored hashed, and it works once.

    `signup` is the person at the page, `app_code` the button that shows the QR code, and `exchange` the phone that has
    scanned it. Between the two requests the test checks the link, the picture and the row in the database.
    `consume_code` marks the code as used in the same statement that finds it, so the second exchange gets nothing. The
    phone ends up with the same token as the page, because both belong to one account. At the end a user like those of
    `app.pair` goes the same way, without any email or password.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Sets PUBLIC_URL.
    """
    monkeypatch.setattr(config, "PUBLIC_URL", "http://My-Mac.local:8000/")
    user = signup(client)
    made = app_code(client, user.headers)
    assert set(made) == {"code", "expires_in", "link", "qr_svg"} and made["expires_in"] == 120
    code = made["code"]
    assert re.fullmatch(r"[A-Za-z0-9_-]{43}", code)
    # The link the Camera app opens: built like app.pair's, from PUBLIC_URL, never from the request.
    assert made["link"] == f"askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&code={code}"
    assert parse_qs(urlsplit(made["link"]).query) == {"url": ["http://my-mac.local:8000"], "code": [code]}
    assert (
        made["qr_svg"]
        == qrcode.make(made["link"], image_factory=qrcode.image.svg.SvgPathImage, border=2).to_string().decode()
    )
    assert made["qr_svg"].startswith("<svg ") and 'viewBox="0 0 ' in made["qr_svg"] and "<script" not in made["qr_svg"]
    row = app_code_row(client, code)  # stored hashed: the code itself is nowhere in the row
    assert (row["kind"], str(row["user_id"]), row["challenge"], row["email"], row["used_at"], float(row["ttl"])) == (
        "app",
        user.id,
        None,
        None,
        None,
        120.0,
    )
    assert code not in str(row)

    phone = signed_in(exchange(client, code))
    assert phone.token == user.token and phone.account == user.account  # the same account, its ordinary token
    assert app_code_row(client, code)["used_at"] is not None
    refused(exchange(client, code), 403, "code_invalid")  # once
    for junk in ("", "x", code[:-1], code.lower(), code + " ", signin.codes.new_app_code()):
        refused(exchange(client, junk), 403, "code_invalid")
    assert f"INFO relay.accounts auth route=exchange status=200 user={user.id}" in LOG

    # No challenge, or a null one: the same thing. Such a code asks for no verifier and ignores one.
    again = app_code(client, user.headers, None)
    assert set(again) == {"code", "expires_in", "link", "qr_svg"} and again["code"] != code
    signed_in(exchange(client, again["code"], RFC7636_VERIFIER))
    signed_in(exchange(client, app_code(client, user.headers)["code"], None))
    # A user made by app.pair has no email and no password: the QR code is how a second phone joins it.
    paired = auth_headers(client, "pair-" + uuid.uuid4().hex[:8])
    joined = exchange(client, app_code(client, paired)["code"])
    assert (
        joined.status_code == 200
        and bearer(joined.json()["token"]) == paired
        and joined.json()["account"]["methods"] == []
    )


def test_a_code_for_the_apps_sign_in_sheet_needs_its_verifier(client):
    """A code caught on its way to the app is worth nothing without the secret the app kept.

    `signup` comes first, and `sheet_code` then makes a new code for every try, since each try ends its code. The route
    uses the code up before it looks at the verifier, so a thief with a wrong verifier gets no second chance, and
    neither does the app itself. Next the route that makes codes is given challenges of the wrong form and refuses them
    all. The last line counts the codes of this user that could still be exchanged, and finds none.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)

    def sheet_code() -> str:
        """Get a code made for the RFC's challenge, and check how it is answered and stored.

        The test takes one for the exchange that works, and one for each wrong verifier. `app_code` asks the relay for
        it, and `app_code_row` reads what was stored. The code then goes straight to `exchange`, well within the sixty
        seconds it lives.

        Returns:
            str: The code.
        """
        made = app_code(client, user.headers, RFC7636_CHALLENGE)
        assert made == {"code": made["code"], "expires_in": 60}  # no link, no QR code: the app is already there
        row = app_code_row(client, made["code"])
        assert row["challenge"] == RFC7636_CHALLENGE and float(row["ttl"]) == 60.0
        return made["code"]

    assert signed_in(exchange(client, sheet_code(), RFC7636_VERIFIER)).token == user.token
    # A wrong verifier burns the code: whoever stole it gets one try, and the app's own try then fails loudly.
    for wrong in ("wrong-" + RFC7636_VERIFIER, "", None, DROP, RFC7636_CHALLENGE):
        code = sheet_code()
        refused(exchange(client, code, wrong), 403, "code_invalid")
        assert app_code_row(client, code)["used_at"] is not None
        refused(exchange(client, code, RFC7636_VERIFIER), 403, "code_invalid")

    for challenge in (
        "",
        "x",
        RFC7636_CHALLENGE[:-1],
        RFC7636_CHALLENGE + "A",
        RFC7636_CHALLENGE[:-1] + "N",
        RFC7636_CHALLENGE.replace("-", "+"),
        "plain-" + "a" * 37,
    ):
        refused(client.post(APP_CODE, headers=user.headers, json={"challenge": challenge}), 422, "invalid_request")
    for challenge in (5, True, [RFC7636_CHALLENGE], {"S256": RFC7636_CHALLENGE}):
        refused(client.post(APP_CODE, headers=user.headers, json={"challenge": challenge}), 422, "invalid_request")
    assert (
        one(client, "select count(*) as n from auth_codes where user_id = %s and used_at is null", (user.id,))["n"] == 0
    )


def test_an_app_code_dies_with_time_with_the_account_and_with_every_sign_out(client):
    """A code still on some screen is a sign-in too: what ends the tokens ends it.

    One user goes through the events that have to end a code nobody has exchanged yet: its age, a disabled account, a
    sign-out everywhere, a new password, a reset, the deletion. The pattern is the same each time: `app_code` makes a
    code, something happens, and `exchange` has to fail. After a sign-out everywhere, a new password or a reset the
    route calls `expire_app_codes`, once the token version, the number signed into every token, has been raised. When
    the account is deleted the database removes the rows of its codes as well. Nobody waits for the time to pass: the
    test moves `expires_at` into the past itself.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    # Time: 120 s for the QR code, 60 s for the sheet.
    for challenge, verifier in ((DROP, DROP), (RFC7636_CHALLENGE, RFC7636_VERIFIER)):
        code = app_code(client, user.headers, challenge)["code"]
        assert one(
            client,
            "update auth_codes set expires_at = now() - interval '1 second' where code_hash = %s returning kind",
            (hashlib.sha256(code.encode()).hexdigest(),),
        )
        refused(exchange(client, code, verifier), 403, "code_invalid")
        assert app_code_row(client, code)["used_at"] is None  # refused for its age, not consumed

    # A disabled account: told so only to whoever holds a good code, and the code is used up.
    code = app_code(client, user.headers)["code"]
    run(client, store.accounts.set_disabled, user.email, "", True)
    refused(exchange(client, signin.codes.new_app_code()), 403, "code_invalid")
    refused(exchange(client, code), 403, "account_disabled")
    run(client, store.accounts.set_disabled, user.email, "", False)
    refused(exchange(client, code), 403, "code_invalid")
    password = user.password
    user = signed_in(login(client, user.email, password))  # disabling moved the version: a new token

    # Sign out everywhere: the phone's token dies, and so does a QR code still on the screen.
    phone = signed_in(exchange(client, app_code(client, user.headers)["code"]))
    pending = app_code(client, user.headers)["code"]
    fresh = signed_in(client.post(ROTATE, headers=user.headers))
    assert me(client, phone.token).status_code == 401 and me(client, fresh.token).status_code == 200
    refused(exchange(client, pending), 403, "code_invalid")
    again = signed_in(exchange(client, app_code(client, fresh.headers)["code"]))
    assert again.token == fresh.token  # a code made after it carries the new token
    # A new password does the same.
    pending = app_code(client, fresh.headers, RFC7636_CHALLENGE)["code"]
    changed = signed_in(change_password(client, fresh.token, password, new_password()))
    refused(exchange(client, pending, RFC7636_VERIFIER), 403, "code_invalid")
    # And a reset.
    pending, new = app_code(client, changed.headers)["code"], new_password()
    after_reset = signed_in(reset(client, user.email, stored_code(client, "reset", email=user.email), new))
    refused(exchange(client, pending), 403, "code_invalid")
    # The account deleted: its codes go with the row.
    code = app_code(client, after_reset.headers)["code"]
    assert delete_account(client, after_reset.token, new).status_code == 204
    assert app_code_row(client, code) is None
    refused(exchange(client, code), 403, "code_invalid")


def test_one_app_code_exchanged_twice_at_the_same_moment_signs_in_once(client, monkeypatch):
    """The code is used up in one SQL statement, so only one of two requests gets the row.

    `signup` and `app_code` prepare one code, then `together` takes the place of `consume_code`. Two threads send the
    same request, and in the relay the two become tasks on one event loop, the thread that serves all the requests in
    turn. They meet in `together` and go to the database side by side. PostgreSQL gives the row to one of them, and that
    one signs in; the other is refused.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Makes the two requests meet at that statement.
    """
    user = signup(client)
    code, real, arrived, both_here = (
        app_code(client, user.headers)["code"],
        store.codes.consume_code,
        [],
        asyncio.Event(),
    )

    async def together(*args):
        """Wait for the other request, then consume the code.

        Both requests are at the statement before either runs it, and they start it in the same turn of
        the event loop: a consume made of a select and then an update lets both through (seen with the
        code broken that way; a wait that polls let the first one finish alone).

        Each of the two requests reaches it from the route `exchange`, where `consume_code` would be called. The one
        that comes first waits for `both_here`, without holding up the event loop, and the one that comes second sets
        it. From there both go on to the real function, and its answer goes back to the route.

        Args:
            *args (str): The hash and the kind, as `consume_code` takes them.

        Returns:
            dict | None: The code's row for the first, None for the second.
        """
        arrived.append(args)
        if len(arrived) == 2:
            both_here.set()
        await both_here.wait()
        return await real(*args)

    monkeypatch.setattr(store.codes, "consume_code", together)
    with ThreadPoolExecutor(2) as threads:
        both = sorted(
            (threads.submit(exchange, client, code) for _ in range(2)), key=lambda reply: reply.result().status_code
        )
    assert len(arrived) == 2  # the two did meet at the statement: without that this test proves nothing
    signed_in(both[0].result())
    refused(both[1].result(), 403, "code_invalid")


def test_a_token_replaced_while_its_request_waits_gets_no_code_and_no_new_token(client):
    """A thief's token, checked a moment before the owner's reset, must not win a code or the newest token.

    The token check keeps a user's row in memory, so the old token still passes it. The two writes that hand out a
    sign-in look at the version once more, in the database.

    `signup` makes an account through the relay, and one request to `/v1/me` puts its row into the memory of
    `current_user`. The test then raises the version in the database behind the relay's back, as a reset on another
    request would. Both writes still pass the token check with the remembered row, so what refuses them is the version
    check of `insert_app_code` and `bump_token_version`. At the end no code is stored and the version has moved only
    once.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    assert me(client, user.token).status_code == 200  # the row is in memory now
    one(client, "update users set token_version = token_version + 1 where id = %s returning id", (user.id,))
    assert client.post(APP_CODE, headers=user.headers, json={"challenge": RFC7636_CHALLENGE}).status_code == 401
    assert client.post(ROTATE, headers=user.headers).status_code == 401
    assert one(client, "select count(*) as n from auth_codes where user_id = %s", (user.id,))["n"] == 0
    assert one(client, "select token_version from users where id = %s", (user.id,))["token_version"] == 2
