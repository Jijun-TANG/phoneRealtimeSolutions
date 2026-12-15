"""Passkeys: adding one, signing in with it, removing it, and every registration and sign-in that must fail."""

import uuid
from functools import partial
from types import SimpleNamespace

import pytest
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, rsa

from app import config, signin, store
from in_process import run

from .authenticator import (
    AT,
    LOCAL,
    MY_PASSKEYS,
    NEW_PASSKEY,
    PASSKEY_OPTIONS,
    SPKI,
    UP,
    UV,
    Authenticator,
    new_passkey_options,
    passkey_challenge,
    passkey_login,
    register_challenge,
    send_passkey,
    with_passkey,
)
from .helpers import (
    APP_CODE,
    DENIED,
    DROP,
    LOG,
    STAMP,
    auth_headers,
    b64url,
    change_password,
    delete_account,
    invite,
    login,
    me,
    new_password,
    one,
    refused,
    reset,
    secret,
    signed_in,
    signup,
    stored_code,
)
from .identity_providers import SMALL_KEY, fresh_nonce, id_token, make_claims, sign_in_with

RSA_PASSKEY = rsa.generate_private_key(65537, 2048)


def passkey_row(client, key: Authenticator) -> dict | None:
    """Read a device's passkey as the relay stored it.

    The replies of the relay never show the counter of a passkey, so the tests read it here, from the database. After a
    sign-in it has to have moved, and after a refused one it must not. No row at all means that the passkey was not let
    in, or that a reset or a deletion has removed it.

    Args:
        client (TestClient): The relay, in process.
        key (Authenticator): The device.

    Returns:
        dict | None: The whole row, None when it is not registered.
    """
    return one(client, "select * from passkeys where credential_id = %s", (key.credential_id,))


def test_passkeys_work_at_public_url_and_at_localhost_and_nowhere_else(client, monkeypatch):
    """Two addresses are allowed, and a page open anywhere else is told which one to use.

    No user and no device are needed, because anybody may ask for the options of a sign-in. The test sends the `Origin`
    header that a browser adds by itself: the address of the page. In the relay `passkey_host` gives it to
    `passkey_rp_id`, which compares it with `PUBLIC_URL` and with localhost. The sentence in the refusal is checked word
    for word, because the person at the page has to follow it.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Sets PUBLIC_URL, https and then plain http.
    """
    monkeypatch.setattr(config, "PUBLIC_URL", "https://My-Mac.tail1234.ts.net/")
    assert signin.passkeys.public_origin() == "https://my-mac.tail1234.ts.net"
    allowed = {
        "https://my-mac.tail1234.ts.net": "my-mac.tail1234.ts.net",
        "https://my-mac.tail1234.ts.net:443": "my-mac.tail1234.ts.net",
        "http://localhost": "localhost",
        LOCAL: "localhost",
        "http://localhost:51234": "localhost",
    }
    for origin, rp_id in allowed.items():
        options = client.post(PASSKEY_OPTIONS, headers={"Origin": origin})
        assert options.status_code == 200 and options.headers["cache-control"] == "no-store", origin
        body = options.json()
        assert (
            set(body) == {"challenge", "rp_id", "timeout_ms"}
            and body["rp_id"] == rp_id
            and body["timeout_ms"] == 120_000
        )
        assert len(body["challenge"]) == 54 and signin.challenges.challenge_ok(secret(body["challenge"]), "passkey")
    nowhere = [
        None,
        "",
        "null",
        "http://127.0.0.1:8000",
        "http://[::1]:8000",
        "https://localhost",
        "https://localhost:8000",
        "http://my-mac.tail1234.ts.net",
        "https://my-mac.tail1234.ts.net:8443",
        "https://evil.example",
        "https://my-mac.tail1234.ts.net.evil.example",
        "http://localhost.evil.example:8000",
        LOCAL + "/",
        LOCAL + "/page",
        "http://user@localhost:8000",
        "http://evil.example#http://localhost",
        "localhost:8000",
        "http://my-mac.local:8000",
        "https://" + "a" * 120 + ".example",
    ]
    for origin in nowhere:
        assert signin.passkeys.passkey_rp_id(origin) is None, origin
        said = refused(
            client.post(PASSKEY_OPTIONS, headers={"Origin": origin} if origin is not None else {}),
            403,
            "origin_not_allowed",
        ).json()["detail"]
        assert "https://my-mac.tail1234.ts.net" in said, origin  # the address that works is always named
    # The sentence a person reads in the Tailscale case: the page is open at an https address
    # that PUBLIC_URL does not name yet. It says which line to change.
    said = refused(
        client.post(PASSKEY_OPTIONS, headers={"Origin": "https://other-mac.tail1234.ts.net"}), 403, "origin_not_allowed"
    ).json()["detail"]
    assert said == (
        "Passkeys are tied to one address. This page is open at https://other-mac.tail1234.ts.net and this "
        "relay's PUBLIC_URL is https://my-mac.tail1234.ts.net. To use passkeys here, set "
        "PUBLIC_URL=https://other-mac.tail1234.ts.net in .env on the Mac and restart the Python relay."
    )
    # An Origin that is not an origin is not repeated, and http anywhere but localhost is not offered as a fix.
    for origin in ("https://evil.example/<script>", "http://my-mac.local:8000"):
        said = refused(client.post(PASSKEY_OPTIONS, headers={"Origin": origin}), 403, "origin_not_allowed").json()[
            "detail"
        ]
        assert origin not in said and "set PUBLIC_URL=" not in said

    monkeypatch.setattr(config, "PUBLIC_URL", "http://my-mac.local:8000")  # the default: plain http on the Wi-Fi
    assert client.post(PASSKEY_OPTIONS, headers={"Origin": LOCAL}).json()["rp_id"] == "localhost"
    refused(
        client.post(PASSKEY_OPTIONS, headers={"Origin": "https://my-mac.tail1234.ts.net"}), 403, "origin_not_allowed"
    )


@pytest.mark.parametrize("kind", ["P-256", "RSA 2048"])
def test_a_passkey_is_added_with_the_password_and_then_signs_in_alone(client, kind):
    """A good passkey from its options to its row, then sign-ins that move its counter.

    The requests follow the order of the page: `signup`, the options, the new passkey, and then a challenge (a random
    text to be signed) and a sign-in with it. `Authenticator` plays the browser and the device in between. Along the way
    `passkey_row` shows what the relay has stored: the public key, and a counter that moves with every sign-in. The
    token is the one that the password gave, so a passkey is a second way into the same account.

    Args:
        client (TestClient): The relay, in process.
        kind (str): The key the device makes.
    """
    user = signup(client)
    key = Authenticator(key=RSA_PASSKEY if kind == "RSA 2048" else None)
    options = register_challenge(client, user)
    assert options == {
        "challenge": options["challenge"],
        "rp": {"id": "localhost", "name": "AskRelay"},
        "user": {"id": b64url(uuid.UUID(user.id).bytes), "name": user.email, "display_name": "Ada Lovelace"},
        "pub_key_cred_params": [{"type": "public-key", "alg": -7}, {"type": "public-key", "alg": -257}],
        "exclude_credentials": [],
        "timeout_ms": 120_000,
    }
    assert len(options["challenge"]) == 54 and signin.challenges.challenge_ok(
        options["challenge"], "register:" + uuid.UUID(user.id).hex
    )

    added = send_passkey(client, user, key.create(options, name="  Touch ID on the Mac "))
    assert added.status_code == 201 and added.headers["cache-control"] == "no-store", added.text
    account = added.json()
    (listed,) = account["passkeys"]
    assert listed == {
        "id": key.credential_id,
        "name": "Touch ID on the Mac",
        "created_at": listed["created_at"],
        "last_used_at": None,
    }
    assert STAMP.fullmatch(listed["created_at"]) and account["methods"] == ["password", "passkey"]
    assert (
        account == user.account | {"methods": account["methods"], "passkeys": [listed]} == me(client, user.token).json()
    )
    row = passkey_row(client, key)
    assert (row["rp_id"], row["alg"], row["sign_count"], bytes(row["public_key"]), str(row["user_id"])) == (
        "localhost",
        key.alg,
        1,
        key.key.public_key().public_bytes(*SPKI),
        user.id,
    )
    assert register_challenge(client, user)["exclude_credentials"] == [key.credential_id]

    # Signing in: no email, no password, and the token is the account's ordinary one.
    back = signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    assert back.token == user.token and back.id == user.id
    (used,) = back.account["passkeys"]
    assert STAMP.fullmatch(used["last_used_at"]) and used | {"last_used_at": None} == listed
    assert passkey_row(client, key)["sign_count"] == 2
    # user_handle is optional: absent, or null. When it is there it is this user.
    signed_in(passkey_login(client, key.get(passkey_challenge(client), user_handle=DROP)), passkeys=1)
    signed_in(passkey_login(client, key.get(passkey_challenge(client), user_handle=None)), passkeys=1)
    assert passkey_row(client, key)["sign_count"] == 4
    assert f"INFO relay.accounts auth route=passkey_login status=200 user={user.id}" in LOG
    assert not any(key.credential_id in line for line in LOG)


def other_key(kind: str) -> bytes:
    """Make a public key for a registration that must fail: of a wrong kind, too small, or sent under a wrong `alg`.

    The table of cases in the test below takes its wrong keys from here, and `Authenticator.create` puts them in the
    body in place of the device's own. In the relay `_load_key` has to turn them away: for their kind, for their size,
    or because they do not fit the number sent along. The two RSA keys are not made here: they are made once, when the
    test files are loaded.

    Args:
        kind (str): `P-384`, `Ed25519`, `RSA 1024` or `RSA 2048`.

    Returns:
        bytes: SubjectPublicKeyInfo, DER.
    """
    key = {
        "P-384": lambda: ec.generate_private_key(ec.SECP384R1()),
        "Ed25519": ed25519.Ed25519PrivateKey.generate,
        "RSA 1024": lambda: SMALL_KEY,
        "RSA 2048": lambda: RSA_PASSKEY,
    }[kind]()
    return key.public_key().public_bytes(*SPKI)


def test_a_registration_that_does_not_verify_adds_nothing_and_burns_nothing(client, monkeypatch):
    """One thing wrong is enough, why is never told, and the challenge stays good for the real thing.

    Two users sign up, and the options for the first one serve all the cases. Each time `Authenticator.create` writes a
    good registration with one part replaced, `send_passkey` offers it, and the account is read again to see that no
    passkey came of it. In the relay `new_passkey` refuses before the route spends the challenge, so the real
    registration still goes through at the end with the same options. After it the same device is offered again, to this
    account and to the other one, and is refused by both: a credential belongs to one account.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Makes a challenge of another relay, and one that has expired.
    """
    user, other = signup(client), signup(client)
    key = Authenticator()
    options = register_challenge(client, user)
    hex_id = uuid.UUID(user.id).hex
    with monkeypatch.context() as patch:
        patch.setattr(signin.challenges, "CHALLENGE_TTL_S", -1)
        expired = signin.challenges.new_challenge("register:" + hex_id)
    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.challenges.new_challenge("register:" + hex_id)
    spent = signin.challenges.new_challenge("register:" + hex_id)
    assert signin.challenges.spend_challenge(spent, "register:" + hex_id)
    good = key.data(UP | UV | AT, None, 1, key.id)
    cases = {
        "the type of a sign-in": {"type": "webauthn.get"},
        "no type": {"type": None},
        "a challenge nobody issued": {"challenge": b64url(uuid.uuid4().bytes * 2 + bytes(8))},
        "a sign-in challenge": {"challenge": signin.challenges.new_challenge("passkey")},
        "an Apple / Google nonce": {"challenge": signin.challenges.new_challenge("signin")},
        "the registration challenge of another user": {"challenge": register_challenge(client, other)["challenge"]},
        "an expired challenge": {"challenge": expired},
        "a spent challenge": {"challenge": spent},
        "the challenge of another relay": {"challenge": foreign},
        "a challenge that is not text": {"challenge": 5},
        "made at another site": {"origin": "https://evil.example"},
        "made at the numeric address": {"origin": "http://127.0.0.1:8000"},
        "made at a look-alike": {"origin": "http://localhost.evil.example:8000"},
        "the hash of another host": {"rp_id": "evil.example"},
        "user not present": {"flags": UV | AT},
        "user not verified": {"flags": UP | AT},
        "no credential data": {"flags": UP | UV},
        "another credential id inside": {"inner_id": uuid.uuid4().bytes * 2},
        "a longer credential id inside": {"inner_id": key.id + b"x"},
        "an id that is not the credential": {"id": b64url(uuid.uuid4().bytes * 2)},
        "an empty id": {"id": "", "inner_id": b""},
        "authenticator data cut after the flags": {"authenticator_data": good[:33]},
        "authenticator data cut inside the credential id": {"authenticator_data": good[:60]},
        "authenticator data that is not base64url": {
            "authenticator_data": b"\xff" * 80,
            "_raw": ("authenticator_data", "+/+/" * 20),
        },
        "client data that is not JSON": {"_raw": ("client_data_json", b64url(b"webauthn.create"))},
        "client data that is a list": {"_raw": ("client_data_json", b64url(b'["webauthn.create"]'))},
        "a P-384 key": {"public_key": other_key("P-384")},
        "an Ed25519 key": {"public_key": other_key("Ed25519"), "alg": -8},
        "an RSA key of 1024 bits": {"public_key": other_key("RSA 1024"), "alg": -257},
        "a P-256 key called RS256": {"alg": -257},
        "an RSA key called ES256": {"public_key": other_key("RSA 2048"), "alg": -7},
        "an algorithm nobody offered": {"alg": -8},
        "something that is not a key": {"public_key": b"not a key"},
        "no key": {"public_key": b""},
    }
    for case, wrong in cases.items():
        raw = wrong.pop("_raw", None)
        body = key.create(options, **wrong)
        if raw:
            body[raw[0]] = raw[1]
        refused(send_passkey(client, user, body), 401, "passkey_invalid")
        assert me(client, user.token).json()["passkeys"] == [], case
    assert one(client, "select count(*) as n from passkeys where user_id = %s", (user.id,))["n"] == 0
    # Someone else's token with this user's challenge: the challenge is the user's, not the bearer's.
    refused(send_passkey(client, other, key.create(options)), 401, "passkey_invalid")

    # None of that spent the challenge: the real thing still goes through, once.
    body = key.create(options)
    assert send_passkey(client, user, body).status_code == 201
    # the same registration again: its challenge is spent
    refused(send_passkey(client, user, body), 401, "passkey_invalid")
    refused(send_passkey(client, user, key.create(register_challenge(client, user))), 409, "passkey_exists")
    # A credential belongs to one account: the same one offered to another account is refused there too.
    refused(send_passkey(client, other, key.create(register_challenge(client, other))), 409, "passkey_exists")
    assert [p["id"] for p in me(client, user.token).json()["passkeys"]] == [key.credential_id]
    assert me(client, other.token).json()["passkeys"] == []
    key.user_handle = uuid.UUID(user.id).bytes
    assert signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1).id == user.id


def test_adding_a_passkey_needs_the_current_password_an_allowed_page_and_a_name(client, providers):
    """A stolen token must not become a way to sign in for good.

    The test takes away one condition after the other, from a user who has everything else. Without a token every route
    refuses, from a wrong page the password is not even looked at, and wrong passwords are counted by `signin.throttle`
    together with those of a password change. Then a good passkey goes through, so the conditions can be met. The last
    users have no password at all, one made through `providers` and one as `app.pair` makes them, and nothing they send
    in its place helps.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    user = signup(client)
    for path in (NEW_PASSKEY, MY_PASSKEYS, APP_CODE):
        denied = client.post(path, json={"current_password": user.password}, headers={"Origin": LOCAL})
        assert denied.status_code == 401 and denied.content == DENIED  # the token first, and its old 401
    assert client.delete(f"{MY_PASSKEYS}/abc").content == DENIED

    # The page: asked before the password, so a page at the wrong address costs no guess.
    for origin in (None, "http://127.0.0.1:8000", "https://evil.example"):
        refused(
            new_passkey_options(client, user, origin=origin, password="wrong-" + new_password()),
            403,
            "origin_not_allowed",
        )
    assert signin.throttle._attempts == {}
    options = register_challenge(client, user)
    key = Authenticator()
    for origin in (None, "http://127.0.0.1:8000", "https://evil.example"):
        refused(send_passkey(client, user, key.create(options), origin), 403, "origin_not_allowed")

    # The name
    for name in ("", "   ", "n" * 81, "two\nlines"):
        refused(send_passkey(client, user, key.create(options, name=name)), 422, "invalid_name")
    for alg in (None, "-7", -7.5, True, [-7], DROP):
        body = key.create(options) | {"public_key_alg": alg}
        refused(
            send_passkey(client, user, {name: value for name, value in body.items() if value is not DROP}),
            422,
            "invalid_request",
        )
    assert me(client, user.token).json()["passkeys"] == []

    # The password: the token alone adds no way to sign in. Five wrong ones lock this user.
    refused(client.post(NEW_PASSKEY, json={}, headers=user.headers | {"Origin": LOCAL}), 422, "invalid_request")
    for _ in range(5):
        refused(new_passkey_options(client, user, password=new_password()), 403, "wrong_password")
    locked = refused(new_passkey_options(client, user), 429, "too_many_attempts")  # even the right one, now
    assert 0 < int(locked.headers["retry-after"]) <= 900
    # one count per user
    refused(change_password(client, user.token, user.password, new_password()), 429, "too_many_attempts")
    signin.throttle._attempts.clear()
    assert send_passkey(client, user, key.create(register_challenge(client, user), name="n" * 80)).status_code == 201
    assert signin.throttle._attempts == {}  # the right password cleared the count

    # An account without a password has nothing to prove itself with: 409, whatever is sent.
    nonce = fresh_nonce(client)
    google = signed_in(
        sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce, invite_code=invite(client)),
        created=True,
    )
    google.password = "anything at all"
    refused(new_passkey_options(client, google), 409, "no_password")
    paired = SimpleNamespace(headers=auth_headers(client, "pair-" + uuid.uuid4().hex[:8]), password="anything at all")
    refused(new_passkey_options(client, paired), 409, "no_password")


def test_ten_passkeys_and_not_one_more(client):
    """The limit holds at the options, at the registration and in the transaction that writes the row.

    One challenge is fetched while there is still room, then `with_passkey` adds ten devices to the account. After that
    the relay says no in three places: when options are asked for, when a passkey for the early challenge is offered,
    and in `insert_passkey`, which the test calls itself through `run`. That function locks the user's row before it
    counts, so of two devices added at the same moment only one can take the last place. Once a passkey has been
    removed, the registration that was refused goes through unchanged.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    early = register_challenge(client, user)  # asked for while there was room
    keys = [with_passkey(client, user)[1] for _ in range(10)]
    account = me(client, user.token).json()
    assert [p["id"] for p in account["passkeys"]] == [key.credential_id for key in keys]  # oldest first
    refused(new_passkey_options(client, user), 409, "too_many_passkeys")
    eleventh = Authenticator()
    body = eleventh.create(early)
    refused(send_passkey(client, user, body), 409, "too_many_passkeys")
    # The transaction that writes the row counts too (two additions at once must count each other).
    made = signin.passkeys.new_passkey(
        uuid.UUID(user.id),
        body["id"],
        body["client_data_json"],
        body["authenticator_data"],
        body["public_key"],
        body["public_key_alg"],
    )
    insert = partial(
        store.passkeys.insert_passkey, uuid.UUID(user.id), body["id"], made.rp_id, made.public_key, made.alg, 1, "x"
    )
    assert (
        run(client, insert, 10) == "too_many"
        and run(client, partial(store.passkeys.insert_passkey, uuid.uuid4(), "x", "localhost", b"", -7, 0, "x"), 10)
        == "gone"
    )
    assert len(me(client, user.token).json()["passkeys"]) == 10

    # Removing one makes room, and the challenge that was refused for "too many" was not spent.
    removed = client.delete(f"{MY_PASSKEYS}/{keys[0].credential_id}", headers=user.headers)
    assert removed.status_code == 200 and len(removed.json()["passkeys"]) == 9
    assert send_passkey(client, user, body).status_code == 201
    assert [p["id"] for p in me(client, user.token).json()["passkeys"]] == [
        key.credential_id for key in (*keys[1:], eleventh)
    ]


def test_a_sign_in_that_does_not_verify_is_refused_and_burns_nothing(client, monkeypatch):
    """One thing wrong is enough, and a counter that does not grow means a copy of the device.

    Two users get a passkey with `with_passkey`, and one challenge serves nearly all the cases. Each case is a good
    sign-in of `Authenticator.get` with one part replaced, and after it `passkey_row` has to show the counter and the
    last use untouched. The relay spends the challenge only after `passkey_assertion` has agreed, so the real sign-in
    still works at the end, and the same one sent again does not. The last tries are signed properly, each for a new
    challenge: there the counter alone tells the relay that something is wrong.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Sets PUBLIC_URL. Makes a challenge of another relay, and an expired one.
    """
    monkeypatch.setattr(config, "PUBLIC_URL", "https://relay.example")
    user, key = with_passkey(client)
    other, other_passkey = with_passkey(client)
    stranger = Authenticator()
    options = passkey_challenge(client)
    with monkeypatch.context() as patch:
        patch.setattr(signin.challenges, "CHALLENGE_TTL_S", -1)
        expired = signin.challenges.new_challenge("passkey")
    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.challenges.new_challenge("passkey")
    spent = signin.challenges.new_challenge("passkey")
    assert signin.challenges.spend_challenge(spent, "passkey")

    def flipped(at: int):
        """Prepare the change of one bit.

        The table of cases uses it for `signature`, and for `after_signing`, which changes the signed data. What it
        gives back is called later, inside `Authenticator.get`, when the signature is already there. Byte 36 is the end
        of the counter, so that case tries to show another count than the one that was signed.

        Args:
            at (int): The byte it is in, counted from 0. With -1, the last byte, the whole data is also appended
                again (`data[0:]`): the length changes too.

        Returns:
            Callable[[bytes], bytes]: What makes the change.
        """
        return lambda data: data[:at] + bytes([data[at] ^ 1]) + data[at + 1 :]

    cases = {
        "the type of a registration": {"type": "webauthn.create"},
        "a challenge nobody issued": {"challenge": b64url(uuid.uuid4().bytes * 2 + bytes(8))},
        "an Apple / Google nonce": {"challenge": signin.challenges.new_challenge("signin")},
        "a registration challenge": {"challenge": register_challenge(client, user)["challenge"]},
        "an expired challenge": {"challenge": expired},
        "a spent challenge": {"challenge": spent},
        "the challenge of another relay": {"challenge": foreign},
        "signed at another site": {"origin": "https://evil.example"},
        "signed at the numeric address": {"origin": "http://127.0.0.1:8000"},
        # An allowed address, with its own rp id hash, but not the one this passkey was made at.
        "signed at the relay's other address": {"origin": "https://relay.example", "rp_id": "relay.example"},
        "the hash of another host": {"rp_id": "relay.example"},
        "user not present": {"flags": UV},
        "user not verified": {"flags": UP},
        "no flags": {"flags": 0},
        "a signature changed at its end": {"signature": flipped(-1)},
        "a signature changed in the middle": {"signature": flipped(20)},
        "a signature cut short": {"signature": lambda signature: signature[:-4]},
        "no signature": {"signature": lambda signature: b""},
        "the signature of another key": {"signer": stranger},
        "authenticator data changed after signing": {"after_signing": flipped(36)},
        "authenticator data cut short": {"after_signing": lambda data: data[:36]},
        "a credential nobody registered": {"id": stranger.credential_id},
        "the credential of someone else": {"id": other_passkey.credential_id},
        "the user handle of someone else": {"user_handle": uuid.UUID(other.id).bytes},
        "an empty user handle": {"user_handle": b""},
        "the counter of the registration again": {"count": 1},
        "a counter at zero": {"count": 0},
    }
    for case, wrong in cases.items():
        refused(passkey_login(client, key.get(options, **wrong)), 401, "passkey_invalid")
        row = passkey_row(client, key)
        assert row["sign_count"] == 1 and row["last_used_at"] is None, case
    assert "INFO relay.accounts auth route=passkey_login status=401 user=- code=passkey_invalid" in LOG

    # None of that spent the challenge. The real assertion signs in, once.
    body = key.get(options)
    assert signed_in(passkey_login(client, body), passkeys=1).id == user.id
    refused(passkey_login(client, body), 401, "passkey_invalid")  # replayed: the challenge is spent
    stored = passkey_row(client, key)["sign_count"]
    assert stored == key.count
    # A new challenge, and a counter that did not grow: a copy of the authenticator.
    for count in (stored, stored - 1, 1, 0):
        refused(passkey_login(client, key.get(passkey_challenge(client), count=count)), 401, "passkey_invalid")
    assert (
        signed_in(passkey_login(client, key.get(passkey_challenge(client), count=stored + 40)), passkeys=1).id
        == user.id
    )
    assert passkey_row(client, key)["sign_count"] == stored + 40


def test_a_passkey_that_does_not_count_keeps_working(client):
    """Passkeys that sync through iCloud Keychain report a counter of zero, always.

    `with_passkey` makes a device that never counts, so only the spent challenge gives away a sign-in that is sent
    twice. Each round signs in, then sends the same body again, which has to fail. After that the test calls
    `passkey_used` directly, without any route, with counters that grow, repeat and fall back. The row has counted by
    then, and so the device with its zero is refused from there on.

    Args:
        client (TestClient): The relay, in process.
    """
    user, key = with_passkey(client, counts=False)
    for _ in range(3):
        body = key.get(passkey_challenge(client))
        assert signed_in(passkey_login(client, body), passkeys=1).id == user.id
        refused(passkey_login(client, body), 401, "passkey_invalid")  # still once per challenge
    assert passkey_row(client, key)["sign_count"] == 0
    # The rule as the database holds it, for two requests that bring the same assertion at once.
    used = partial(run, client, store.passkeys.passkey_used, key.credential_id)
    assert [used(0), used(0), used(7), used(7), used(6), used(0), used(8)] == [
        True,
        True,
        True,
        False,
        False,
        False,
        True,
    ]
    assert run(client, store.passkeys.passkey_used, "no such credential", 1) is False
    # Once it has counted, zero is going backwards.
    refused(passkey_login(client, key.get(passkey_challenge(client))), 401, "passkey_invalid")


def test_a_reset_removes_the_passkeys_the_old_password_let_in(client):
    """Nobody keeps a way in after the owner's reset.

    A passkey is added with the current password. Whoever knew the password that a reset replaces
    (someone who made the account under another person's address, or read the password on the way)
    must not keep a way in: the reset from the Mac ends every one of them.

    Two users have a passkey each, and the first signs in with it to show that it works. A reset with a wrong code comes
    first and removes nothing. The good one, with a code from `stored_code`, ends in `reset_password`, which sets the
    password and deletes the passkeys of this user in one transaction: both happen, or neither. The device still has its
    key, but the relay does not know it any more. Then the owner adds another one with the new password, and the account
    has both ways in again.

    Args:
        client (TestClient): The relay, in process.
    """
    user, key = with_passkey(client)
    bystander, their_key = with_passkey(client)
    signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    refused(reset(client, user.email, "ZZZZZ-ZZZZZ", new_password()), 403, "code_invalid")
    assert passkey_row(client, key) is not None  # a reset that is refused removes nothing
    done = signed_in(reset(client, user.email, stored_code(client, "reset", email=user.email), new := new_password()))
    assert done.account["methods"] == ["password"] and passkey_row(client, key) is None
    refused(passkey_login(client, key.get(passkey_challenge(client))), 401, "passkey_invalid")
    assert passkey_row(client, their_key) is not None  # nobody else's
    signed_in(passkey_login(client, their_key.get(passkey_challenge(client))), passkeys=1)
    # with the new password the owner adds a passkey again
    done.password = new
    with_passkey(client, done)
    assert signed_in(login(client, user.email, new), passkeys=1).account["methods"] == ["password", "passkey"]


def test_a_passkey_id_no_database_holds_is_refused_like_any_other(client):
    """An id with a NUL in it is the ordinary refusal, never a 500.

    It passes every check before the lookup (anyone gets a challenge), and Postgres takes no such text.

    The device has a real key, but no account knows it. In the relay `store.passkeys.passkey` sees the NUL, the
    character with the value zero, and answers that there is no such passkey without asking the database. The route that
    removes a passkey gets such ids in its address, and `delete_passkey` does the same there. The user of that part
    still has the one passkey at the end.

    Args:
        client (TestClient): The relay, in process.
    """
    key = Authenticator()
    for odd in ("\u0000", "abc\u0000def", key.credential_id + "\u0000"):
        refused(
            passkey_login(client, key.get(passkey_challenge(client), id=odd, user_handle=DROP)), 401, "passkey_invalid"
        )
    user, _ = with_passkey(client)
    refused(client.delete(f"{MY_PASSKEYS}/%00", headers=user.headers), 404, "not_found")
    refused(client.delete(f"{MY_PASSKEYS}/a%00b", headers=user.headers), 404, "not_found")
    assert len(me(client, user.token).json()["passkeys"]) == 1


def test_a_passkey_of_a_disabled_account_is_told_so_only_after_it_verified(client):
    """Without the key the answer is the one every bad passkey gets. Enabling brings back no old token.

    `with_passkey` makes the user and the device, then `set_disabled` switches the account off in the database. A
    signature by another device is refused in `passkey_assertion`, and the reply does not mention the account. The right
    one passes every check and is refused only in `signed_in` of `common.py`, the last step of every sign-in. That try
    has spent its challenge, so the sign-in after the enabling fetches a new one, and gets a token other than the one
    from before.

    Args:
        client (TestClient): The relay, in process.
    """
    user, key = with_passkey(client)
    assert run(client, store.accounts.set_disabled, user.email, "", True)["id"] == uuid.UUID(user.id)
    options = passkey_challenge(client)
    # nothing, without the key
    refused(passkey_login(client, key.get(options, signer=Authenticator())), 401, "passkey_invalid")
    refused(passkey_login(client, key.get(options)), 403, "account_disabled")
    assert f"INFO relay.accounts auth route=passkey_login status=403 user={user.id} code=account_disabled" in LOG
    run(client, store.accounts.set_disabled, user.email, "", False)
    back = signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    assert (
        back.token != user.token
        and me(client, back.token).status_code == 200
        and me(client, user.token).status_code == 401
    )


def test_removing_a_passkey_needs_only_the_token_and_only_removes_ones_own(client):
    """Someone else's passkey answers like one that does not exist, and a removed one signs nobody in.

    Two users have a passkey each. `delete_passkey` looks for the id and the owner in one statement, so an id of the
    other user is as unknown as one that was made up. After the removal the account is what it was before the passkey,
    and the device cannot sign in any more. Then the second account is deleted, and its passkey goes with it, because
    the database removes whatever hangs on the user's row.

    Args:
        client (TestClient): The relay, in process.
    """
    user, key = with_passkey(client)
    other, other_passkey = with_passkey(client)
    for unknown in (other_passkey.credential_id, b64url(uuid.uuid4().bytes), "x"):
        gone = refused(client.delete(f"{MY_PASSKEYS}/{unknown}", headers=user.headers), 404, "not_found")
        assert gone.headers["cache-control"] == "no-store"
    assert len(me(client, other.token).json()["passkeys"]) == 1 == len(me(client, user.token).json()["passkeys"])

    removed = client.delete(f"{MY_PASSKEYS}/{key.credential_id}", headers=user.headers)
    # methods: password only
    assert removed.status_code == 200 and removed.json() == user.account == me(client, user.token).json()
    refused(client.delete(f"{MY_PASSKEYS}/{key.credential_id}", headers=user.headers), 404, "not_found")
    refused(passkey_login(client, key.get(passkey_challenge(client))), 401, "passkey_invalid")
    assert signed_in(passkey_login(client, other_passkey.get(passkey_challenge(client))), passkeys=1).id == other.id
    # A deleted account takes its passkeys with it.
    assert delete_account(client, other.token, other.password).status_code == 204
    assert passkey_row(client, other_passkey) is None
    refused(passkey_login(client, other_passkey.get(passkey_challenge(client))), 401, "passkey_invalid")
