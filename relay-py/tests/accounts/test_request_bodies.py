"""A request body no account route can read: too large, not JSON, a field missing or of the wrong type.

Route numbers are those of BUILD_PLAN §6.5.
"""

import json

import pytest

from .authenticator import LOCAL, MY_PASSKEYS, NEW_PASSKEY, PASSKEY_LOGIN, PASSKEY_OPTIONS
from .helpers import APP_CODE, DELETE, DROP, EXCHANGE, PASSWORD, RESET, ROTATE, SIGNUP, me, refused, secret, signup

GOOD_BODY = {  # every field a string, as each route asks; what the values are does not matter here
    ("POST", "/v1/auth/email/login"): ("email", "password"),
    ("POST", SIGNUP): ("email", "password", "name"),
    ("POST", RESET): ("email", "code", "password"),
    ("POST", "/v1/auth/apple"): ("identity_token", "nonce"),
    ("POST", "/v1/auth/google"): ("id_token", "nonce"),
    ("POST", "/v1/auth/supabase"): ("access_token",),
    ("PATCH", "/v1/me"): ("name",),
    ("POST", PASSWORD): ("current_password", "new_password"),
    ("POST", DELETE): (),
}
OPTIONAL = {
    ("POST", SIGNUP): ("invite_code",),
    ("POST", "/v1/auth/apple"): ("name", "invite_code"),
    ("POST", "/v1/auth/google"): ("invite_code",),
    ("POST", "/v1/auth/supabase"): ("invite_code",),
    ("POST", DELETE): ("current_password",),
}
PASSKEY_BODIES = {  # route -> (text fields, whole-number fields, optional text fields)
    PASSKEY_LOGIN: (("id", "client_data_json", "authenticator_data", "signature"), (), ("user_handle",)),
    EXCHANGE: (("code",), (), ("verifier",)),
    NEW_PASSKEY: (("current_password",), (), ()),
    MY_PASSKEYS: (("name", "id", "client_data_json", "authenticator_data", "public_key"), ("public_key_alg",), ()),
    APP_CODE: ((), (), ("challenge",)),
}
JSON = {"Content-Type": "application/json"}


@pytest.mark.parametrize("method, path", list(GOOD_BODY))
def test_a_body_that_cannot_be_read_is_refused_in_the_one_error_shape(client, providers, project, method, path):
    """Size, type and fields are refused with a code and a sentence, never with FastAPI's list, and change nothing.

    pytest runs this once for each route of `GOOD_BODY`, with a new user from `signup`. `providers` is needed because
    the Apple and Google routes look at their settings first: switched off, they answer 404 and never read a body. All
    these routes read what comes with `read_body` and `read_fields` of `common.py`, which is why one test can hold them
    all to the same refusals. The order counts too: the size comes before the type, and the type before the fields. At
    the end the account is what it was, except for the name where the route sets one.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        project (SupabaseProject): The same for Supabase.
        method (str): The HTTP method of the route.
        path (str): Its path.
    """
    user = signup(client)
    required, optional = GOOD_BODY[method, path], OPTIONAL.get((method, path), ())
    good = dict.fromkeys(required, "x")

    def send(content, headers=JSON):
        """Send a raw body to the route, signed in.

        The test hands over raw bytes, since most of these bodies are broken on purpose and no client would write them.
        The token always goes along, although the sign-in routes do not ask for it. A body in pieces announces no
        length, so `read_body` has to count while it reads.

        Args:
            content (bytes | Iterator[bytes]): The body, or its pieces: then no length is announced.
            headers (dict): Its Content-Type, or none.

        Returns:
            httpx.Response: The reply, not checked.
        """
        return client.request(method, path, content=content, headers={**user.headers, **headers})

    def not_about_the_body(response):
        """Check that the route went on to look at what the fields say.

        The values in these bodies mean nothing, so some other refusal is what one expects here: a wrong password, an
        email that is none. The test only wants to know that `read_body` and `read_fields` had no objection. It asks
        this for bodies that are unusual but allowed, such as one of exactly the largest size.

        Args:
            response (httpx.Response): The reply, whatever it thinks of the values.
        """
        assert response.status_code not in (413, 415) and response.json().get("code") != "invalid_request", (
            response.text
        )

    # 413: over 16 KiB, whether the length is announced or the body comes in pieces
    refused(send(b" " * (16 * 1024 + 1)), 413, "too_large")
    refused(send(iter([b" " * 9000, b" " * 9000])), 413, "too_large")
    refused(send(b"x" * 20_000, {"Content-Type": "text/plain"}), 413, "too_large")  # the size comes before the type
    not_about_the_body(send(json.dumps(good | {"padding": "p" * 16_000}).ljust(16 * 1024).encode()))  # exactly 16 KiB

    # 415: a body that is there and is not application/json. Parameters and case do not count.
    for kind in (
        {},
        {"Content-Type": "text/plain"},
        {"Content-Type": "application/x-www-form-urlencoded"},
        {"Content-Type": "application/jsonx"},
    ):
        refused(send(json.dumps(good).encode(), kind), 415, "unsupported_media_type")
    for kind in ("application/json; charset=utf-8", "Application/JSON", " application/json ;x=y"):
        not_about_the_body(send(json.dumps(good).encode(), {"Content-Type": kind}))

    # 422 invalid_request: never FastAPI's list. An empty body means {} and needs no Content-Type.
    for content in (
        b"not JSON",
        b"[]",
        b'"text"',
        b"null",
        b"5",
        b"{",
        b"\xff\xfe",
        b'{"a": NaN, }',
        json.dumps([good]).encode(),
    ):
        refused(send(content), 422, "invalid_request")
    for name in required:
        refused(
            send(json.dumps({key: value for key, value in good.items() if key != name}).encode()),
            422,
            "invalid_request",
        )
        for wrong in (None, 5, 1.5, True, ["x"], {"a": "x"}, "\ud800"):  # the last: a lone surrogate
            refused(send(json.dumps(good | {name: wrong}).encode()), 422, "invalid_request")
    for name in optional:
        for wrong in (5, False, ["x"], {"a": "x"}, "\ud800"):
            refused(send(json.dumps(good | {name: wrong}).encode()), 422, "invalid_request")
        not_about_the_body(send(json.dumps(good | {name: None}).encode()))  # a field marked ? may be null
    not_about_the_body(send(json.dumps(good | {"unknown": [1, 2]}).encode()))  # what is not asked for is not read
    for empty in (send(b"", {}), send(b"", {"Content-Type": "text/plain"}), send(b"{}")):
        if required:
            refused(empty, 422, "invalid_request")
        else:  # route 15: no field is required, so the account's password decides
            refused(empty, 403, "wrong_password")
    renamed = {"name": "x"} if path == "/v1/me" else {}  # the bodies that were fine did what they say
    assert me(client, user.token).json() == user.account | renamed  # and no other changed anything


def test_the_routes_without_fields_take_no_body_or_any_small_one(client):
    """What they are sent is not looked at, only its size.

    Two routes are meant: the one that gives out a nonce, a random text for one sign-in with Apple or Google, and the
    one that signs out everywhere. They call `read_body` and look at nothing it returns, so only the size can be wrong.
    Each nonce goes to `secret`, like all that the relay hands out. The user's token still works at the end, so the
    sign-out that was refused for its size has signed nobody out.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    for content, headers in ((None, {}), (b"", {"Content-Type": "text/plain"}), (b"{}", JSON), (b"{}", {})):
        made = client.post("/v1/auth/challenge", content=content, headers=headers)
        assert (
            made.status_code == 200 and set(made.json()) == {"nonce", "expires_in"} and made.json()["expires_in"] == 600
        )
        assert len(secret(made.json()["nonce"])) == 54 and made.headers["cache-control"] == "no-store"
    for path in ("/v1/auth/challenge", ROTATE):
        refused(client.post(path, content=b" " * 20_000, headers=user.headers), 413, "too_large")
    assert me(client, user.token).status_code == 200  # the refused rotate rotated nothing


@pytest.mark.parametrize("path", list(PASSKEY_BODIES))
def test_the_passkey_and_code_routes_refuse_a_body_they_cannot_read(client, path):
    """The same rules, and for the one whole number: no text, no fraction, no boolean.

    This is the same test for the routes of `PASSKEY_BODIES`, one run for each, with a new user every time. The requests
    come with a token and from an allowed page, so nothing but the body can be the reason for a refusal. `read_fields`
    is at work here as well, this time with a whole number among the fields: the algorithm of a new passkey. The route
    that gives the options of a sign-in reads no field, so at the end only its limit on the size is tried.

    Args:
        client (TestClient): The relay, in process.
        path (str): The route, a key of PASSKEY_BODIES.
    """
    user = signup(client)
    texts, numbers, optional = PASSKEY_BODIES[path]
    good = dict.fromkeys(texts, "x") | dict.fromkeys(numbers, -7)

    def send(content, headers=JSON):
        """Send a raw body to the route, signed in and from an allowed page.

        Besides the token it sends the `Origin` header, the address of the page, because the routes that add a passkey
        ask for it. The bytes go out as they are, so the test can send what no browser would. The test gives the reply
        to `refused`, or to `not_about_the_body` when the body was allowed.

        Args:
            content (bytes | Iterator[bytes]): The body, or its pieces: then no length is announced.
            headers (dict): Its Content-Type, or none.

        Returns:
            httpx.Response: The reply, not checked.
        """
        return client.post(path, content=content, headers={**user.headers, "Origin": LOCAL, **headers})

    def not_about_the_body(response):
        """Check that the route went on to look at what the fields say.

        It is for bodies that are allowed although their values mean nothing: an optional field that is null, or a field
        nobody asked for. The route may then refuse the passkey or the code, and that is fine. What it may not do is
        complain about the size, the type or the form.

        Args:
            response (httpx.Response): The reply, whatever it thinks of the values.
        """
        assert response.status_code not in (413, 415) and response.json().get("code") != "invalid_request", (
            response.text
        )

    refused(send(b" " * (16 * 1024 + 1)), 413, "too_large")
    refused(send(iter([b" " * 9000, b" " * 9000])), 413, "too_large")
    for kind in ({}, {"Content-Type": "text/plain"}):
        refused(send(json.dumps(good).encode(), kind), 415, "unsupported_media_type")
    for content in (b"not JSON", b"[]", b"null", b"{", json.dumps([good]).encode()):
        refused(send(content), 422, "invalid_request")
    for name in texts:
        refused(
            send(json.dumps({key: value for key, value in good.items() if key != name}).encode()),
            422,
            "invalid_request",
        )
        for wrong in (None, 5, True, ["x"], "\ud800"):
            refused(send(json.dumps(good | {name: wrong}).encode()), 422, "invalid_request")
    for name in numbers:
        for wrong in (DROP, None, "-7", -7.0, 1.5, True, [-7]):
            body = {key: value for key, value in (good | {name: wrong}).items() if value is not DROP}
            refused(send(json.dumps(body).encode()), 422, "invalid_request")
    for name in optional:
        for wrong in (5, False, ["x"], "\ud800"):
            refused(send(json.dumps(good | {name: wrong}).encode()), 422, "invalid_request")
        not_about_the_body(send(json.dumps(good | {name: None}).encode()))
    not_about_the_body(send(json.dumps(good | {"unknown": [1, 2]}).encode()))
    if not texts:  # route 19: an empty body means {}, with or without a Content-Type
        for empty in (send(b"", {}), send(b"", {"Content-Type": "text/plain"}), send(b"{}")):
            assert empty.status_code == 201
    refused(client.post(PASSKEY_OPTIONS, content=b" " * 20_000, headers={"Origin": LOCAL}), 413, "too_large")
    assert client.post(PASSKEY_OPTIONS, content=b"{}", headers={"Origin": LOCAL, **JSON}).status_code == 200
    assert me(client, user.token).json() == user.account  # none of it added a passkey
