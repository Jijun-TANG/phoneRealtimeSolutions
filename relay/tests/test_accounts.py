"""Accounts: signing in, the account routes, the command line and the purge addition.

The same app, database and bucket as test_api.py (see conftest.py). No network: Apple and Google
are a key-set server on 127.0.0.1 and ID tokens signed here, with RSA keys made when the module
is imported. Every email, password, code, nonce, ID token and relay token used below is
remembered (`secret`): the last test reads the log of the whole run and must find none of them.
"""
import ast
import asyncio
import base64
import hashlib
import hmac
import json
import logging
import re
import subprocess
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

import pytest
import qrcode
import qrcode.image.svg
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, padding, rsa

from test_api import JPEG, ask, events, new_session, run

from app import accounts, config, signin, store, users

RELAY_DIR = Path(__file__).resolve().parents[1]
STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z")  # 2026-12-09T10:11:12.123456Z
CODE = re.compile(r"\b[0-9A-HJKMNP-TV-Z]{5}-[0-9A-HJKMNP-TV-Z]{5}\b")
KEY, OTHER_KEY = (rsa.generate_private_key(65537, 2048) for _ in range(2))
SMALL_KEY = rsa.generate_private_key(65537, 1024)
ISSUER = {"apple": "https://appleid.apple.com", "google": "https://accounts.google.com"}
AUDIENCE = {"apple": "com.example.AskRelay", "google": "1234567890-abcdef0123456789.apps.googleusercontent.com"}
TOKEN_FIELD = {"apple": "identity_token", "google": "id_token"}
DROP = object()  # in a dict of changes: leave this key out

# ------------------------------------------------------------------- what must stay secret

SECRETS: set[str] = set()
LOG: list[str] = []


def secret(value: str) -> str:
    SECRETS.add(value)
    return value


class _Collector(logging.Handler):
    def emit(self, record: logging.LogRecord) -> None:
        LOG.append(self.format(record))  # with the traceback, when there is one


@pytest.fixture(scope="module", autouse=True)
def log_of_the_run():
    handler, root = _Collector(), logging.getLogger()
    handler.setFormatter(logging.Formatter("%(levelname)s %(name)s %(message)s"))
    level = root.level
    root.addHandler(handler)
    root.setLevel(logging.INFO)  # what the relay prints in service (main.py: basicConfig)
    yield
    root.removeHandler(handler)
    root.setLevel(level)


@pytest.fixture(autouse=True)
def cheap_and_clean(monkeypatch):
    """scrypt at toy cost, and nothing left from the test before: counts, spent nonces, key sets."""
    monkeypatch.setattr(signin, "SCRYPT_LOG_N", 4)
    monkeypatch.setattr(accounts, "SWEEP_AFTER_S", 0.0)  # in service 150 s: no test leaves a sweep waiting that long
    signin._attempts.clear()
    signin._spent.clear()
    for provider in signin._key_sets:
        signin._key_sets[provider] = signin.KeySet()


# --------------------------------------------------------------------------------- helpers


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def new_email() -> str:
    return secret(f"u{uuid.uuid4().hex[:14]}@example.org")


def new_password() -> str:
    return secret("pw-" + uuid.uuid4().hex)


def bearer(token: str) -> dict:
    return {"Authorization": "Bearer " + token}


def one(client, sql: str, params: tuple = ()) -> dict | None:
    return run(client, store._one, sql, params)


def stored_code(client, kind: str, *, email=None, ttl=3600, code=None) -> str:
    """Put a code in the database the way the command line does, and return it as it is shown."""
    code = secret(code or signin.new_code())
    secret(signin.normalize_code(code))
    run(client, partial(store.insert_code, signin.hash_code(signin.normalize_code(code)), kind, ttl, email=email))
    return code


def invite(client, **options) -> str:
    return stored_code(client, "invite", **options)


def refused(response, status: int, code: str):
    """Every refusal of an account route: {"detail": one sentence, "code": machine code}, nothing else."""
    assert response.status_code == status, response.text
    body = response.json()
    assert set(body) == {"detail", "code"} and body["code"] == code, body
    assert isinstance(body["detail"], str) and body["detail"].endswith(".") and "\n" not in body["detail"]
    return response


def signed_in(response, status: int = 200, created: bool = False, passkeys: int = 0) -> SimpleNamespace:
    """An AuthResult, checked field for field."""
    assert response.status_code == status, response.text
    body = response.json()
    assert set(body) == {"token", "account", "created"} and body["created"] is created
    account = body["account"]
    assert set(account) == {"id", "name", "email", "methods", "passkeys", "created_at"}
    assert uuid.UUID(account["id"]) and STAMP.fullmatch(account["created_at"]) and len(account["passkeys"]) == passkeys
    assert re.fullmatch(r"[0-9a-f]{32}\.[0-9a-f]{64}", body["token"]) and body["token"].startswith(uuid.UUID(account["id"]).hex)
    secret(body["token"])
    secret(body["token"].split(".")[1])
    return SimpleNamespace(token=body["token"], headers=bearer(body["token"]), id=account["id"], account=account,
                           email=account["email"])


def signup(client, *, email=None, password=None, name="Ada Lovelace") -> SimpleNamespace:
    email, password = email or new_email(), password or new_password()
    response = client.post("/v1/auth/email/signup",
                           json={"email": email, "password": password, "name": name, "invite_code": invite(client)})
    user = signed_in(response, 201, created=True)
    user.password = password
    return user


def login(client, email: str, password: str, **kwargs):
    return client.post("/v1/auth/email/login", json={"email": email, "password": password}, **kwargs)


def me(client, token: str):
    return client.get("/v1/me", headers=bearer(token))


def cli(*args: str, module: str = "app.account") -> subprocess.CompletedProcess:
    """The command line as the Mac's owner runs it: its own process, the test database."""
    return subprocess.run([sys.executable, "-m", module, *args], cwd=RELAY_DIR, capture_output=True, text=True, timeout=120)


def wait_until(condition, seconds: float = 5.0) -> None:
    deadline = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < deadline, "never happened"
        time.sleep(0.01)


@contextmanager
def held_hashes(monkeypatch):
    """Every scrypt waits until the block ends (or `release.set()`): lets requests pile up or line up."""
    release, real = threading.Event(), signin._scrypt

    def held(*args):
        release.wait(20)
        return real(*args)

    with monkeypatch.context() as patch:
        patch.setattr(signin, "_scrypt", held)
        try:
            yield release
        finally:
            release.set()


# ------------------------------------------------------------------ Apple and Google stand-in


class KeyServer:
    """Answers at the key-set URLs of Apple and Google."""

    def __init__(self) -> None:
        self.keys: dict[str, list[dict]] = {}
        self.hits: dict[str, int] = {"apple": 0, "google": 0}
        self.down = False
        self.body: bytes | None = None  # served instead of the key set
        server = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                provider = self.path.strip("/")
                server.hits[provider] += 1
                if server.down:
                    self.send_error(503)
                    return
                body = server.body if server.body is not None else json.dumps({"keys": server.keys[provider]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args) -> None:
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def url(self, provider: str) -> str:
        return f"http://127.0.0.1:{self.httpd.server_port}/{provider}"


def jwk(key, kid: str) -> dict:
    numbers = key.public_key().public_numbers()
    as_bytes = lambda n: n.to_bytes((n.bit_length() + 7) // 8, "big")  # noqa: E731
    return {"kty": "RSA", "use": "sig", "alg": "RS256", "kid": kid, "n": b64url(as_bytes(numbers.n)), "e": b64url(as_bytes(numbers.e))}


@pytest.fixture(scope="module")
def key_server():
    server = KeyServer()
    yield server
    server.httpd.shutdown()


@pytest.fixture
def providers(monkeypatch, key_server):
    """Apple and Google sign-in switched on, their keys served from 127.0.0.1."""
    key_server.keys = {"apple": [jwk(KEY, "k1"), jwk(SMALL_KEY, "k-small")], "google": [jwk(KEY, "k1"), jwk(SMALL_KEY, "k-small")]}
    key_server.hits, key_server.down, key_server.body = {"apple": 0, "google": 0}, False, None
    monkeypatch.setattr(config, "APPLE_BUNDLE_ID", AUDIENCE["apple"])
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", AUDIENCE["google"])
    monkeypatch.setattr(config, "APPLE_JWKS_URL", key_server.url("apple"))
    monkeypatch.setattr(config, "GOOGLE_JWKS_URL", key_server.url("google"))
    config.check()
    return key_server


def fresh_nonce(client) -> str:
    return secret(client.post("/v1/auth/challenge").json()["nonce"])


def make_claims(provider: str, challenge: str, /, **changes) -> dict:
    """What Apple or Google would sign for a sign-in asked with this relay's challenge as the nonce."""
    now = int(time.time())
    claims = {"iss": ISSUER[provider], "aud": AUDIENCE[provider], "iat": now, "exp": now + 600,
              "sub": f"{provider}-{uuid.uuid4().hex}", "nonce": signin.nonce_hash(challenge),
              "email": new_email(), "email_verified": "true" if provider == "apple" else True, **changes}
    return {name: value for name, value in claims.items() if value is not DROP}


def id_token(claims: dict, *, key=KEY, kid="k1", header: dict | None = None) -> str:
    head = {"alg": "RS256", "kid": kid, "typ": "JWT", **(header or {})}
    head = {name: value for name, value in head.items() if value is not DROP}
    signed = f"{b64url(json.dumps(head).encode())}.{b64url(json.dumps(claims).encode())}"
    token = f"{signed}.{b64url(key.sign(signed.encode(), padding.PKCS1v15(), hashes.SHA256()))}"
    for part in (token, *token.split(".")[1:]):  # the claims hold the email: they are as secret as the whole
        secret(part)
    return token


def sign_in_with(client, provider: str, token: str, nonce: str, **extra):
    return client.post(f"/v1/auth/{provider}", json={TOKEN_FIELD[provider]: token, "nonce": nonce, **extra})


def rewind(provider: str, seconds: float, *, only_the_try: bool = False) -> None:
    """Make the relay's copy of a key set `seconds` older."""
    keys = signin._key_sets[provider]
    keys.tried_at -= seconds
    if not only_the_try:
        keys.fetched_at -= seconds


# ------------------------------------------------------------------------- rules (no I/O)


def test_nonce_hash_vector_shared_with_the_swift_tests():
    # The app hands this hash to Apple / Google. The same vector is in the Swift tests.
    assert signin.nonce_hash("askrelay-test-nonce") == "1262ac261efcc698e471521f27927d2976a0d2ebb7abf695381635d5882f39cf"


def test_email_name_and_password_rules():
    assert signin.clean_email("  Ada@Example.ORG \n") == "ada@example.org"
    assert signin.clean_email("a" * 249 + "@b.co") is not None  # 254 characters
    for bad in ("", "ada", "@example.org", "ada@", "ada@example", "a@b@c.org", "ada @example.org", "ada@exa mple.org",
                "ada\t@example.org", "ada@example.org\x00", "ada\u00a0@example.org", "ada\u200b@example.org",
                "a" * 250 + "@b.co"):
        assert signin.clean_email(bad) is None, repr(bad)

    assert signin.clean_name("  Ada Lovelace ") == "Ada Lovelace" and signin.clean_name("Zoë 李") == "Zoë 李"
    assert signin.clean_name("x" * 80) == "x" * 80
    for bad in ("", "   ", "x" * 81, "a\nb", "evil\x1b[31m", "a\u200bb", "a\x00"):
        assert signin.clean_name(bad) is None, repr(bad)

    assert signin.new_password("12345678", None) == "12345678" and signin.new_password("x" * 128, None)
    assert signin.new_password("1234567", None) is None and signin.new_password("x" * 129, None) is None
    assert signin.new_password("ada@example.org", "ada@example.org") is None
    assert signin.new_password("Ada@Example.ORG", "ada@example.org") is None  # the email, however it is cased
    assert signin.new_password("ｐａｓｓｗｏｒｄ１", None) == "password1" and signin.nfkc("ﬁancée") == "fiancée"  # NFKC


def test_a_password_hash_carries_its_cost_and_is_checked_at_that_cost(monkeypatch):
    monkeypatch.setattr(signin, "SCRYPT_LOG_N", 15)  # the real cost, once
    started = time.perf_counter()
    stored = signin._hash_password("correct horse")
    cost = time.perf_counter() - started
    assert re.fullmatch(r"scrypt\$15\$8\$3\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=", stored)  # 16-byte salt, 32-byte key
    assert 0.02 < cost < 10  # real work (about 0.2 s here), and maxmem lets n = 2^15 run at all
    assert signin._check_password("correct horse", stored) and not signin._check_password("correct horsf", stored)
    assert signin._hash_password("correct horse") != stored  # a salt of its own
    assert not signin.needs_rehash(stored)
    monkeypatch.setattr(signin, "SCRYPT_LOG_N", 16)
    assert signin.needs_rehash(stored)
    monkeypatch.setattr(signin, "SCRYPT_LOG_N", 4)
    assert signin._check_password("correct horse", stored)  # at ITS cost, read back from the string
    assert not signin.needs_rehash(stored)  # above today's cost: left alone
    for junk in (None, "", "not a hash", "bcrypt$15$8$3$AAAA$AAAA", "scrypt$x$8$3$AAAA$AAAA"):
        assert not signin._check_password("correct horse", junk)
    assert signin.needs_rehash("not a hash")


def test_codes_are_crockford_and_typing_is_forgiven():
    codes = {signin.new_code() for _ in range(300)}
    assert len(codes) == 300 and all(CODE.fullmatch(code) for code in codes)
    assert signin.normalize_code(" o1il-abcde \n") == "0111ABCDE"
    assert signin.normalize_code("abcde 12345") == signin.normalize_code("ABCDE-12345") == "ABCDE12345"
    assert signin.hash_code("ABCDE12345") == hashlib.sha256(b"ABCDE12345").hexdigest()


def test_challenges_are_stateless_bound_to_a_purpose_and_spent_once(monkeypatch):
    challenge = signin.new_challenge("signin")
    assert re.fullmatch(r"[A-Za-z0-9_-]{54}", challenge) and signin.new_challenge("signin") != challenge
    assert signin.challenge_ok(challenge, "signin") and signin.challenge_ok(challenge, "signin")  # looking spends nothing
    for purpose in ("passkey", "register:" + uuid.uuid4().hex, "signin:", ""):
        assert not signin.challenge_ok(challenge, purpose) and not signin.spend_challenge(challenge, purpose)
    for at in (0, 21, 30, 53):  # the random part, the expiry, the MAC, the last character's spare bits
        changed = challenge[:at] + ("A" if challenge[at] != "A" else "B") + challenge[at + 1:]
        assert not signin.challenge_ok(changed, "signin"), at
    for junk in ("", "x", "A" * 54, challenge + "A", challenge[:-1], "é" * 54, "*" + challenge[1:], challenge + "\n"):
        assert not signin.challenge_ok(junk, "signin"), junk

    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.new_challenge("signin")
    with monkeypatch.context() as patch:
        patch.setattr(signin, "CHALLENGE_TTL_S", -1)
        expired = signin.new_challenge("signin")
    assert not signin.challenge_ok(foreign, "signin") and not signin.spend_challenge(foreign, "signin")
    assert not signin.challenge_ok(expired, "signin") and not signin.spend_challenge(expired, "signin")

    assert signin.spend_challenge(challenge, "signin") is True
    assert signin.spend_challenge(challenge, "signin") is False and not signin.challenge_ok(challenge, "signin")
    signin._spent[b"long gone" * 3] = int(time.time()) - 1
    assert signin.spend_challenge(signin.new_challenge("passkey"), "passkey")
    assert len(signin._spent) == 2  # what has expired is forgotten: the set does not grow for ever


def test_the_throttle_counts_per_key_slides_and_is_capped(monkeypatch):
    key = "someone@example.org"
    assert [signin.throttled(key) for _ in range(5)] == [0] * 5
    wait = signin.throttled(key)
    assert 895 <= wait <= 900
    assert signin.throttled(key) <= wait and len(signin._attempts[key]) == 5  # a refused try is not counted: the wait does not grow
    assert signin.throttled("someone-else@example.org") == 0
    signin.unthrottle(key)
    assert signin.throttled(key) == 0

    now = time.monotonic()
    signin._attempts[key] = [now - 899.5, now, now, now, now]
    assert signin.throttled(key) == 1  # half a second left: never 0 while it is refused
    signin._attempts[key][0] -= 1  # the oldest try is now 15 minutes old
    assert signin.throttled(key) == 0 and signin.throttled(key) > 0

    monkeypatch.setattr(signin, "THROTTLE_KEYS", 3)
    signin._attempts.clear()
    for name in "abcd":
        signin.throttled(name)
    assert list(signin._attempts) == ["b", "c", "d"]  # full: the oldest key went
    signin._attempts["c"] = [time.monotonic() - 1000]
    signin.throttled("e")
    assert list(signin._attempts) == ["b", "d", "e"]  # full again: what had expired went first


def test_config_refuses_settings_that_cannot_be_right(monkeypatch):
    config.check()
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", AUDIENCE["google"])
    config.check()
    for bad in ("my-client-id", "123-ABC.apps.googleusercontent.com", "x123-abc.apps.googleusercontent.com",
                "123-abc.apps.googleusercontent.com.evil.org", "123-abc.apps.googleusercontent.com\n",
                "123-abc_apps.googleusercontent.com", "-abc.apps.googleusercontent.com"):
        monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", bad)
        with pytest.raises(SystemExit, match="GOOGLE_CLIENT_ID"):
            config.check()
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", "")
    monkeypatch.setattr(config, "APPLE_JWKS_URL", "http://keys.example.org/auth/keys")  # keys over plain http
    with pytest.raises(SystemExit, match="APPLE_JWKS_URL"):
        config.check()


def test_the_account_code_never_reads_the_caller_address():
    # Behind the Rust relay every caller is 127.0.0.1, Host is rewritten, and X-Forwarded-For / -Proto
    # are whatever the caller sent: no request.client, no request.url, no request.base_url.
    for module in ("accounts.py", "signin.py", "users.py"):
        tree = ast.parse((RELAY_DIR / "app" / module).read_text(encoding="utf-8"))
        assert not {"client", "url", "base_url"} & {node.attr for node in ast.walk(tree) if isinstance(node, ast.Attribute)}, module
        names = {node.value.lower() for node in ast.walk(tree) if isinstance(node, ast.Constant) and isinstance(node.value, str)}
        assert not {"x-forwarded-for", "x-forwarded-proto", "x-forwarded-host", "x-real-ip", "forwarded", "host"} & names, module


# ------------------------------------------------------- Apple / Google: tokens that must fail


def _flipped(token: str) -> str:
    head, body, signature = token.split(".")
    raw = bytearray(base64.urlsafe_b64decode(signature + "=="))
    raw[10] ^= 1
    return secret(f"{head}.{body}.{b64url(bytes(raw))}")


def _other_claims(token: str, claims: dict) -> str:
    """The signature of one token on the claims of another."""
    head, _, signature = token.split(".")
    return secret(f"{head}.{secret(b64url(json.dumps(claims).encode()))}.{signature}")


def _hs256_keyed_with_the_public_key(claims: dict) -> str:
    # The classic confusion: a verifier that takes the algorithm from the token checks an HMAC
    # with the "key" it has, the public one, which everybody knows.
    signed = f"{b64url(json.dumps({'alg': 'HS256', 'kid': 'k1'}).encode())}.{secret(b64url(json.dumps(claims).encode()))}"
    for encoding, form in ((serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo),
                           (serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)):
        mac = hmac.new(KEY.public_key().public_bytes(encoding, form), signed.encode(), hashlib.sha256).digest()
        yield secret(f"{signed}.{b64url(mac)}")


# name -> (changes to the claims, how the token is made from them)
BAD_TOKENS = {
    "signed by another key": ({}, lambda c: id_token(c, key=OTHER_KEY)),
    "one bit of the signature flipped": ({}, lambda c: _flipped(id_token(c))),
    "claims changed after signing": ({}, lambda c: _other_claims(id_token(c), c | {"sub": "somebody-else"})),
    "alg none, no signature": ({}, lambda c: id_token(c, header={"alg": "none"}).rsplit(".", 1)[0] + "."),
    "alg none, with a signature": ({}, lambda c: id_token(c, header={"alg": "none"})),
    "alg RS384": ({}, lambda c: id_token(c, header={"alg": "RS384"})),
    "alg in a list": ({}, lambda c: id_token(c, header={"alg": ["RS256"]})),
    "HS256 keyed with the public key (PEM)": ({}, lambda c: list(_hs256_keyed_with_the_public_key(c))[0]),
    "HS256 keyed with the public key (DER)": ({}, lambda c: list(_hs256_keyed_with_the_public_key(c))[1]),
    "a crit header": ({}, lambda c: id_token(c, header={"crit": ["exp"]})),
    "kid that is a number": ({}, lambda c: id_token(c, header={"kid": 1})),
    "no kid": ({}, lambda c: id_token(c, header={"kid": DROP})),
    "its own key in the header": ({}, lambda c: id_token(c, key=OTHER_KEY, header={"jwk": jwk(OTHER_KEY, "k1")})),
    "its own key set in the header": ({}, lambda c: id_token(c, key=OTHER_KEY, header={"jku": "https://evil.example.org/keys"})),
    "an unknown kid": ({}, lambda c: id_token(c, key=OTHER_KEY, kid="k-unknown")),
    "a key under 2048 bits": ({}, lambda c: id_token(c, key=SMALL_KEY, kid="k-small")),
    "another audience": ({"aud": "com.example.SomethingElse"}, id_token),
    "the audience in a list": ({"aud": "list"}, id_token),
    "no audience": ({"aud": DROP}, id_token),
    "another issuer": ({"iss": "https://accounts.example.org"}, id_token),
    "the issuer in a list": ({"iss": "list"}, id_token),
    "expired": ({"exp": int(time.time()) - 120}, id_token),
    "exp true": ({"exp": True}, id_token),
    "exp as text": ({"exp": str(int(time.time()) + 600)}, id_token),
    "exp Infinity": ({"exp": float("inf")}, id_token),
    "no exp": ({"exp": DROP}, id_token),
    "an empty sub": ({"sub": ""}, id_token),
    "a sub that is a number": ({"sub": 12345}, id_token),
    "no sub": ({"sub": DROP}, id_token),
    "more than 8 KiB": ({"padding": "x" * 8000}, id_token),
    "two parts": ({}, lambda c: id_token(c).rsplit(".", 1)[0]),
    "four parts": ({}, lambda c: id_token(c) + ".AAAA"),
    "claims that are not an object": ({}, lambda c: id_token(["not", "an", "object"])),
    "a header that is not JSON": ({}, lambda c: "bm90IGpzb24." + id_token(c).split(".", 1)[1]),
    "characters that are not base64url": ({}, lambda c: id_token(c).replace(".", ".*", 1)),
    "not a token at all": ({}, lambda c: "héllo"),
}


@pytest.mark.parametrize("provider", ["apple", "google"])
@pytest.mark.parametrize("case", list(BAD_TOKENS))
def test_an_id_token_that_does_not_verify_is_refused(client, providers, provider, case):
    changes, make = BAD_TOKENS[case]
    for name, value in changes.items():
        if value == "list":  # the right value, wrapped in a list
            changes = changes | {name: [make_claims(provider, "x")[name]]}
    nonce = fresh_nonce(client)
    claims = make_claims(provider, nonce, **changes)
    refused(sign_in_with(client, provider, make(claims), nonce, invite_code=invite(client)), 401, "invalid_token")
    assert signin.challenge_ok(nonce, "signin")  # a token that fails does not burn the nonce
    assert one(client, "select 1 as found from identities where subject = %s", (str(claims.get("sub")),)) is None
    # and the very same claims, properly signed, pass: the refusal above was about that one thing
    if not changes:
        signed_in(sign_in_with(client, provider, id_token(claims), nonce, invite_code=invite(client)), created=True)


@pytest.mark.parametrize("provider", ["apple", "google"])
def test_exp_has_a_minute_of_leeway(client, providers, provider):
    nonce = fresh_nonce(client)
    late = id_token(make_claims(provider, nonce, exp=int(time.time()) - 30))
    signed_in(sign_in_with(client, provider, late, nonce, invite_code=invite(client)), created=True)


def test_a_token_from_the_other_provider_is_refused(client, providers):
    # Both stand-ins publish the same key, so only `iss` and `aud` tell the two apart.
    for sent_to, made_for in (("google", "apple"), ("apple", "google")):
        nonce = fresh_nonce(client)
        token = id_token(make_claims(made_for, nonce))
        refused(sign_in_with(client, sent_to, token, nonce, invite_code=invite(client)), 401, "invalid_token")
        mixed = id_token(make_claims(made_for, nonce, aud=AUDIENCE[sent_to]))  # right audience, wrong issuer
        refused(sign_in_with(client, sent_to, mixed, nonce, invite_code=invite(client)), 401, "invalid_token")
        assert signin.challenge_ok(nonce, "signin")


@pytest.mark.parametrize("provider", ["apple", "google"])
def test_the_nonce_is_this_relays_single_use_and_bound_to_the_token(client, providers, provider):
    def attempt(challenge, **changes):
        return sign_in_with(client, provider, id_token(make_claims(provider, challenge, **changes)), challenge)

    # replayed: the first token verifies (403: no invite, so no account), which spends the nonce
    nonce = fresh_nonce(client)
    refused(attempt(nonce), 403, "invite_required")
    refused(attempt(nonce), 401, "nonce_invalid")
    assert not signin.challenge_ok(nonce, "signin")

    # unknown: never issued by this relay
    made_up = secret(b64url(bytes(range(40))))
    refused(attempt(made_up), 401, "nonce_invalid")
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = secret(signin.new_challenge("signin"))
    refused(attempt(foreign), 401, "nonce_invalid")

    # mismatched: the token was asked for with another nonce than the one sent along
    one_nonce, another = fresh_nonce(client), fresh_nonce(client)
    token = id_token(make_claims(provider, one_nonce))
    refused(sign_in_with(client, provider, token, another), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=one_nonce), 401, "nonce_invalid")  # the nonce itself where its hash belongs
    refused(attempt(one_nonce, nonce=DROP), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=12345), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=signin.nonce_hash(one_nonce).upper()), 401, "nonce_invalid")
    assert signin.challenge_ok(one_nonce, "signin") and signin.challenge_ok(another, "signin")  # nothing was spent

    # expired, and a challenge made for something else
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(signin, "CHALLENGE_TTL_S", -1)
        expired = fresh_nonce(client)
    refused(attempt(expired), 401, "nonce_invalid")
    refused(attempt(secret(signin.new_challenge("passkey"))), 401, "nonce_invalid")


def test_a_provider_that_is_not_configured_is_a_404(client, providers, monkeypatch):
    monkeypatch.setattr(config, "APPLE_BUNDLE_ID", "")
    assert client.get("/v1/auth/config").json() == {
        "providers": ["email", "passkey", "google"], "google_client_id": AUDIENCE["google"], "signup": "invite"}
    nonce = fresh_nonce(client)
    token = id_token(make_claims("apple", nonce, aud=""))
    refused(sign_in_with(client, "apple", token, nonce), 404, "provider_disabled")
    with pytest.raises(signin.TokenRefused):  # even asked directly: an empty audience matches nothing
        asyncio.run(signin.verify_id_token("apple", token, nonce))
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", "")
    refused(sign_in_with(client, "google", "x.y.z", nonce), 404, "provider_disabled")
    assert client.get("/v1/auth/config").json() == {"providers": ["email", "passkey"], "google_client_id": None, "signup": "invite"}


# -------------------------------------------------------------------- the providers' key sets


def test_a_key_set_is_fetched_once_and_refetched_only_within_limits(client, providers):
    def attempt(key=KEY, kid="k1"):
        nonce = fresh_nonce(client)
        return sign_in_with(client, "apple", id_token(make_claims("apple", nonce), key=key, kid=kid), nonce)

    refused(attempt(), 403, "invite_required")  # the token verified
    refused(attempt(), 403, "invite_required")
    assert providers.hits == {"apple": 1, "google": 0}  # one fetch, then memory; Google's set was not touched

    # An unknown kid inside 5 minutes of a fetch: no second fetch. Anyone can send one.
    providers.keys["apple"] = [jwk(OTHER_KEY, "k2")]
    for _ in range(3):
        refused(attempt(OTHER_KEY, "k2"), 401, "invalid_token")
    assert providers.hits["apple"] == 1
    # Five minutes later an unknown kid is worth one fetch: Apple has rotated its keys.
    rewind("apple", 301)
    refused(attempt(OTHER_KEY, "k2"), 403, "invite_required")
    assert providers.hits["apple"] == 2
    refused(attempt(), 401, "invalid_token")  # the whole set was replaced: the old key went with it
    assert providers.hits["apple"] == 2
    # After 6 hours the set is fetched again, even for a kid it knows.
    rewind("apple", 6 * 3600 + 1)
    refused(attempt(OTHER_KEY, "k2"), 403, "invite_required")
    assert providers.hits["apple"] == 3


def test_a_provider_that_cannot_be_reached_is_a_503_and_is_not_hammered(client, providers):
    def attempt():
        nonce = fresh_nonce(client)
        response = sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce)
        return response, nonce

    providers.down = True
    response, nonce = attempt()
    refused(response, 503, "provider_unavailable")
    assert signin.challenge_ok(nonce, "signin")  # nothing was verified: the nonce is still good
    refused(attempt()[0], 503, "provider_unavailable")
    assert providers.hits["google"] == 1  # after a failure: one try per 15 seconds, not one per request
    rewind("google", 16, only_the_try=True)
    refused(attempt()[0], 503, "provider_unavailable")
    assert providers.hits["google"] == 2

    providers.down = False
    refused(attempt()[0], 503, "provider_unavailable")  # still inside the 15 seconds
    rewind("google", 16, only_the_try=True)
    refused(attempt()[0], 403, "invite_required")
    assert providers.hits["google"] == 3

    # Google goes away again. The keys in memory are trusted for a day, and tries stay 15 s apart.
    providers.down = True
    rewind("google", 6 * 3600 + 1)
    refused(attempt()[0], 403, "invite_required")
    refused(attempt()[0], 403, "invite_required")
    assert providers.hits["google"] == 4
    rewind("google", 18 * 3600)
    refused(attempt()[0], 503, "provider_unavailable")


@pytest.mark.parametrize("what", ["nothing listens", "not JSON", "no keys", "over 64 KiB", "only a small key", "junk entries"])
def test_a_key_set_that_cannot_be_used_is_a_503(client, providers, monkeypatch, what):
    if what == "nothing listens":
        monkeypatch.setattr(config, "APPLE_JWKS_URL", "http://127.0.0.1:9/keys")
    providers.body = {
        "not JSON": b"<html>sorry</html>",
        "no keys": b'{"keys": []}',
        "over 64 KiB": json.dumps({"keys": [jwk(KEY, "k1")], "padding": "x" * 70_000}).encode(),
        "only a small key": json.dumps({"keys": [jwk(SMALL_KEY, "k1")]}).encode(),
        "junk entries": json.dumps({"keys": ["k1", 7, None, {"kty": "RSA", "kid": "k1"}, {"kty": "EC", "kid": "k1"},
                                             jwk(KEY, "k1") | {"n": "****"}, jwk(KEY, "k1") | {"use": "enc"},
                                             jwk(KEY, "k1") | {"kid": 1}]}).encode(),
    }.get(what)
    nonce = fresh_nonce(client)
    refused(sign_in_with(client, "apple", id_token(make_claims("apple", nonce)), nonce), 503, "provider_unavailable")
    assert any(line.startswith("WARNING relay.signin key set not fetched from http://127.0.0.1:") for line in LOG[-4:])
    # one good entry among the junk is enough
    providers.body = json.dumps({"keys": ["junk", jwk(KEY, "k1")]}).encode()
    monkeypatch.setattr(config, "APPLE_JWKS_URL", providers.url("apple"))
    rewind("apple", 16, only_the_try=True)
    refused(sign_in_with(client, "apple", id_token(make_claims("apple", nonce)), nonce), 403, "invite_required")


def test_two_sign_ins_at_once_share_one_fetch(client, providers, monkeypatch):
    real, started = signin._fetch_keys, []

    def slow(url):
        started.append(url)
        time.sleep(0.3)
        return real(url)

    monkeypatch.setattr(signin, "_fetch_keys", slow)

    def attempt(_):
        nonce = fresh_nonce(client)
        return sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce).status_code

    with ThreadPoolExecutor(4) as threads:
        assert list(threads.map(attempt, range(4))) == [403] * 4  # all verified
    assert len(started) == 1 and providers.hits["google"] == 1


# ---------------------------------------------------- Apple / Google: accounts and invites


def test_google_creates_an_account_with_an_invite_then_just_signs_in(client, providers):
    email, subject = new_email(), "google-" + uuid.uuid4().hex

    def attempt(**extra):
        nonce = fresh_nonce(client)
        claims = make_claims("google", nonce, sub=subject, email=email.upper(), name="  Grace Hopper ")
        return sign_in_with(client, "google", id_token(claims), nonce, **extra)

    refused(attempt(), 403, "invite_required")
    refused(attempt(invite_code=None), 403, "invite_required")  # null is "not sent"
    refused(attempt(invite_code="ZZZZZ-ZZZZZ"), 403, "invite_invalid")
    refused(attempt(invite_code=invite(client, ttl=-1)), 403, "invite_invalid")
    refused(attempt(invite_code=stored_code(client, "reset", email=email)), 403, "invite_invalid")  # a reset code is no invite
    code = invite(client)
    user = signed_in(attempt(invite_code=code), created=True)  # 200, not 201: the route's one success status
    assert user.account["email"] == email and user.account["name"] == "Grace Hopper" and user.account["methods"] == ["google"]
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
    def attempt(claims_changes, **extra):
        nonce = fresh_nonce(client)
        return sign_in_with(client, "apple", id_token(make_claims("apple", nonce, **claims_changes)), nonce, **extra)

    email = new_email()
    user = signed_in(attempt({"email": email}, name=" Alan Turing ", invite_code=invite(client)), created=True)
    assert user.account["name"] == "Alan Turing" and user.account["email"] == email and user.account["methods"] == ["apple"]

    # A name the relay cannot show is dropped, not a reason to fail a sign-in Apple will not repeat.
    odd = signed_in(attempt({}, name="evil\x1b[31m", invite_code=invite(client)), created=True)
    nameless = signed_in(attempt({}, invite_code=invite(client)), created=True)
    for account in (odd.account, nameless.account):
        assert re.fullmatch(r"acct-[0-9a-f]{8}", account["name"])  # no display name: users.name stands in

    # An email the provider does not vouch for is not used at all: not stored, not compared.
    for verified in (False, "false", "True", 1, None, DROP):
        loose = signed_in(attempt({"email": email, "email_verified": verified}, invite_code=invite(client)), created=True)
        assert loose.account["email"] is None and loose.id != user.id
    assert one(client, "select count(*) as n from users where email = %s", (email,))["n"] == 1


def test_an_email_that_already_has_an_account_is_not_linked(client, providers):
    owner = signup(client)
    code = invite(client)
    for provider in ("apple", "google"):
        nonce, subject = fresh_nonce(client), f"{provider}-{uuid.uuid4().hex}"
        token = id_token(make_claims(provider, nonce, sub=subject, email=owner.email))
        refused(sign_in_with(client, provider, token, nonce, invite_code=code), 409, "email_in_use")
        nonce = fresh_nonce(client)  # said even without an invite: the address is the caller's own, Google says so
        token = id_token(make_claims(provider, nonce, sub=subject, email=owner.email))
        refused(sign_in_with(client, provider, token, nonce), 409, "email_in_use")
        assert one(client, "select 1 as found from identities where subject = %s", (subject,)) is None
    assert me(client, owner.token).json()["methods"] == ["password"]  # nothing was added to the account
    # ... and the invite was not burned by the refusals
    nonce = fresh_nonce(client)
    signed_in(sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce, invite_code=code), created=True)


def test_an_invite_bound_to_an_email_only_makes_that_account(client, providers):
    email = new_email()
    code = invite(client, email=email)

    def attempt(provider, **claims_changes):
        nonce = fresh_nonce(client)
        return sign_in_with(client, provider, id_token(make_claims(provider, nonce, **claims_changes)), nonce, invite_code=code)

    refused(attempt("google"), 403, "invite_invalid")  # another address
    refused(attempt("apple", email=email, email_verified=False), 403, "invite_invalid")  # the address, not vouched for
    refused(client.post("/v1/auth/email/signup", json={"email": new_email(), "password": new_password(), "name": "x",
                                                         "invite_code": code}), 403, "invite_invalid")
    assert signed_in(attempt("google", email=email), created=True).account["email"] == email


def test_a_disabled_account_is_told_so_only_after_the_provider_vouched(client, providers):
    subject = "google-" + uuid.uuid4().hex

    def attempt(key=KEY):
        nonce = fresh_nonce(client)
        return sign_in_with(client, "google", id_token(make_claims("google", nonce, sub=subject), key=key), nonce,
                            invite_code=invite(client))

    user = signed_in(attempt(), created=True)
    name = one(client, "select name from users where id = %s", (user.id,))["name"]
    assert run(client, store.set_disabled, None, name, True)["id"] == uuid.UUID(user.id)
    refused(attempt(OTHER_KEY), 401, "invalid_token")  # without a valid token: nothing about the account
    refused(attempt(), 403, "account_disabled")
    run(client, store.set_disabled, None, name, False)
    assert signed_in(attempt()).id == user.id


# ------------------------------------------------------------------------- email: sign up

SIGNUP = "/v1/auth/email/signup"


def signup_body(client, **changes) -> dict:
    return {"email": new_email(), "password": new_password(), "name": "Ada Lovelace", "invite_code": invite(client), **changes}


def code_row(client, code: str) -> dict | None:
    return one(client, "select kind, email, used_at, extract(epoch from expires_at - now()) as seconds_left "
                       "from auth_codes where code_hash = %s", (signin.hash_code(signin.normalize_code(code)),))


def test_signup_makes_an_account_whose_token_is_the_relays_ordinary_token(client):
    email, password = new_email(), new_password()
    typed = invite(client).lower().replace("-", " ")  # typed by hand: case, the dash and spaces do not count
    response = client.post(SIGNUP, json={"email": f"  {email.upper()} ", "password": password,
                                         "name": "  Ada Lovelace ", "invite_code": f" {typed} "})
    user = signed_in(response, 201, created=True)
    assert response.headers["cache-control"] == "no-store"
    assert user.account == {"id": user.id, "name": "Ada Lovelace", "email": email, "methods": ["password"],
                            "passkeys": [], "created_at": user.account["created_at"]}
    assert me(client, user.token).json() == user.account

    row = one(client, "select name, email, password_hash, token_version from users where id = %s", (user.id,))
    assert row["name"] == f"acct-{uuid.UUID(user.id).hex[:8]}" and row["email"] == email  # what the relays log is not the email
    assert row["password_hash"].startswith("scrypt$4$8$3$") and password not in row["password_hash"]
    assert user.token == config.make_token(uuid.UUID(user.id), 1)  # the format every phone already holds

    done = events(ask(client, user.headers, new_session(client, user.headers)))[-1][1]  # every existing route takes it
    assert done["status"] == "answered"
    assert any(line.endswith(f"relay ask user={row['name']} ask={done['ask_id']} deadline=10s model=fake status=answered "
                             f"ttfa_ms={done['ttfa_ms']} total_ms={done['total_ms']} overhead_ms={done['overhead_ms']}")
               for line in LOG)


@pytest.mark.parametrize("field, value, code", [
    ("email", "not-an-email", "invalid_email"), ("email", "ada@example", "invalid_email"), ("email", "", "invalid_email"),
    ("email", "a da@example.org", "invalid_email"), ("email", "a@b@example.org", "invalid_email"),
    ("email", "x" * 250 + "@b.co", "invalid_email"),
    ("password", "1234567", "weak_password"), ("password", "x" * 129, "weak_password"), ("password", "the email", "weak_password"),
    ("name", "", "invalid_name"), ("name", "   ", "invalid_name"), ("name", "x" * 81, "invalid_name"), ("name", "a\nb", "invalid_name"),
])
def test_signup_says_what_is_wrong_and_keeps_the_invite(client, field, value, code):
    body = signup_body(client)
    wrong = body | {field: body["email"].upper() if value == "the email" else value}
    refused(client.post(SIGNUP, json=wrong), 422, code)
    assert code_row(client, body["invite_code"])["used_at"] is None
    signed_in(client.post(SIGNUP, json=body), 201, created=True)


def test_an_invite_makes_one_account(client):
    for bad in ("ZZZZZ-ZZZZZ", "", "x" * 3000, invite(client, ttl=-1), stored_code(client, "reset", email=new_email())):
        refused(client.post(SIGNUP, json=signup_body(client, invite_code=bad)), 403, "invite_invalid")
    code = invite(client)
    assert code_row(client, code)["used_at"] is None
    assert one(client, "select count(*) as n from auth_codes where code_hash in (%s, %s)",
               (code, signin.normalize_code(code)))["n"] == 0  # stored hashed: the code itself is not in the table
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 201, created=True)
    assert code_row(client, code)["used_at"] is not None
    refused(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 403, "invite_invalid")  # reused

    # typed with the look-alikes: O for 0, I and L for 1
    stored_code(client, "invite", code="01A1B-CDEF0")
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code="oiaLb cdefO")), 201, created=True)


def test_a_signup_that_fails_does_not_burn_the_invite(client):
    taken = signup(client)
    body = signup_body(client)
    refused(client.post(SIGNUP, json=body | {"email": taken.email}), 409, "email_in_use")
    refused(client.post(SIGNUP, json=body | {"email": f" {taken.email.upper()}"}), 409, "email_in_use")
    # The invite was consumed inside the transaction that found the email taken: rolled back with it.
    assert code_row(client, body["invite_code"])["used_at"] is None
    assert one(client, "select count(*) as n from users where email = %s", (taken.email,))["n"] == 1
    signed_in(client.post(SIGNUP, json=body), 201, created=True)
    # Without a good invite nothing is said about the email: 403, not 409.
    refused(client.post(SIGNUP, json=signup_body(client, email=taken.email, invite_code="ZZZZZ-ZZZZZ")), 403, "invite_invalid")
    refused(client.post(SIGNUP, json=body | {"email": taken.email}), 403, "invite_invalid")  # the invite is used by now


def test_one_invite_used_twice_at_the_same_moment_makes_one_account(client, monkeypatch):
    code = invite(client)
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(2) as threads:
        both = [threads.submit(client.post, SIGNUP, json=signup_body(client, invite_code=code)) for _ in range(2)]
        wait_until(lambda: signin._hashing == 2)  # both have looked at the invite and found it good
        release.set()
        replies = sorted(both, key=lambda reply: reply.result().status_code)
    signed_in(replies[0].result(), 201, created=True)
    refused(replies[1].result(), 403, "invite_invalid")


# -------------------------------------------------------------------------- email: log in


def test_login_and_the_one_answer_to_every_wrong_guess(client, providers, monkeypatch):
    user = signup(client)
    nonce = fresh_nonce(client)
    google_email = new_email()  # an account that has no password at all
    signed_in(sign_in_with(client, "google", id_token(make_claims("google", nonce, email=google_email)), nonce,
                           invite_code=invite(client)), created=True)

    costs, real = [], signin._scrypt
    monkeypatch.setattr(signin, "_scrypt", lambda password, salt, *cost: costs.append(cost) or real(password, salt, *cost))
    again = signed_in(login(client, f" {user.email.upper()}\n", user.password))
    assert again.id == user.id and again.token == user.token and again.account == user.account

    wrong = refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    unknown = refused(login(client, new_email(), user.password), 401, "invalid_credentials")
    not_an_email = refused(login(client, "not an email", user.password), 401, "invalid_credentials")
    no_password = refused(login(client, google_email, user.password), 401, "invalid_credentials")
    huge = refused(login(client, user.email, secret("x" * 5000)), 401, "invalid_credentials")
    for other in (unknown, not_an_email, no_password, huge):
        assert other.content == wrong.content and dict(other.headers) == dict(wrong.headers)  # byte for byte
    # ... and each cost exactly one hash, at the same cost: "no such account" is as slow as "wrong password"
    assert costs == [(4, 8, 3)] * 6


def test_a_password_is_normalised_the_same_way_when_set_and_when_typed(client):
    user = signup(client, password=secret("Ｐａｓｓ-ｗｏｒｄ-１２３ﬁ"))  # full-width letters, a ligature
    assert signed_in(login(client, user.email, secret("Pass-word-123fi"))).id == user.id
    assert signed_in(login(client, user.email, user.password)).id == user.id
    refused(login(client, user.email, secret("pass-word-123fi")), 401, "invalid_credentials")  # case still counts


def test_five_wrong_passwords_lock_that_email_and_only_that_email(client):
    user, other = signup(client), signup(client)
    for n in range(5):
        refused(login(client, user.email, new_password(), headers={"X-Forwarded-For": f"10.0.0.{n}"}), 401, "invalid_credentials")
    locked = refused(login(client, user.email, user.password), 429, "too_many_attempts")  # even the right password now
    assert 895 <= int(locked.headers["retry-after"]) <= 900
    # however the address is written, and wherever the request claims to come from
    refused(login(client, f" {user.email.upper()}", user.password, headers={"X-Forwarded-For": "203.0.113.9"}), 429, "too_many_attempts")
    signed_in(login(client, other.email, other.password))  # nobody else is locked

    ghost = new_email()  # an address without an account is locked the same way: the lock tells nothing either
    for _ in range(5):
        refused(login(client, ghost, new_password()), 401, "invalid_credentials")
    refused(login(client, ghost, new_password()), 429, "too_many_attempts")

    signin._attempts[user.email][0] -= 15 * 60  # a quarter of an hour after the first failure: one more try
    signed_in(login(client, user.email, user.password))
    for _ in range(2):  # a success starts the count again: 4 failures, a success, 4 failures, and still not locked
        for _ in range(4):
            refused(login(client, user.email, new_password()), 401, "invalid_credentials")
        signed_in(login(client, user.email, user.password))


def test_a_full_hash_queue_answers_busy_instead_of_queueing(client, monkeypatch):
    user = signup(client)
    body = signup_body(client)
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(10) as threads:
        waiting = [threads.submit(login, client, new_email(), new_password()) for _ in range(10)]
        wait_until(lambda: signin._hashing == 10)  # 2 being computed, 8 waiting: full
        busy = refused(login(client, user.email, user.password), 429, "busy")
        assert busy.headers["retry-after"] == "2"
        refused(client.post(SIGNUP, json=body), 429, "busy")
        refused(client.post("/v1/me/password", headers=user.headers,
                            json={"current_password": user.password, "new_password": new_password()}), 429, "busy")
        refused(client.post("/v1/me/delete", headers=user.headers, json={"current_password": user.password}), 429, "busy")
        assert user.email not in signin._attempts and user.id not in signin._attempts  # turned away is not a failed guess
        release.set()
        assert [reply.result().status_code for reply in waiting] == [401] * 10
    assert signin._hashing == 0
    signed_in(login(client, user.email, user.password))
    signed_in(client.post(SIGNUP, json=body), 201, created=True)  # the invite survived being turned away


def test_a_login_rehashes_a_password_stored_below_todays_cost(client, monkeypatch):
    user = signup(client)

    def stored() -> str:
        return one(client, "select password_hash from users where id = %s", (user.id,))["password_hash"]

    before = stored()
    assert before.startswith("scrypt$4$8$3$")
    monkeypatch.setattr(signin, "SCRYPT_LOG_N", 5)
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    assert stored() == before  # a wrong password changes nothing
    assert signed_in(login(client, user.email, user.password)).token == user.token  # no token dies for it
    assert stored().startswith("scrypt$5$8$3$")
    after = stored()
    signed_in(login(client, user.email, user.password))
    assert stored() == after and me(client, user.token).status_code == 200


def test_a_disabled_account_is_told_so_only_with_the_right_password(client):
    user = signup(client)
    assert me(client, user.token).status_code == 200  # the token check remembers this row for 30 s
    assert run(client, store.set_disabled, user.email, "", True)["id"] == uuid.UUID(user.id)
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")  # nothing, to someone without the password
    refused(login(client, user.email, user.password), 403, "account_disabled")
    assert me(client, user.token).status_code == 401
    run(client, store.set_disabled, user.email, "", False)
    back = signed_in(login(client, user.email, user.password))
    assert back.token != user.token and me(client, back.token).status_code == 200  # at once, not 30 s later
    assert me(client, user.token).status_code == 401  # disabling moved the version: the old token stays dead


# ----------------------------------------------------------------------- email: reset

RESET = "/v1/auth/email/reset"


def reset(client, email: str, code: str, password: str):
    return client.post(RESET, json={"email": email, "code": code, "password": password})


def test_a_reset_code_sets_a_new_password_and_kills_every_token(client):
    user, other = signup(client), signup(client)
    code, spare = (stored_code(client, "reset", email=user.email) for _ in range(2))
    others_code = stored_code(client, "reset", email=other.email)
    new = new_password()

    refused(reset(client, other.email, code, new), 403, "code_invalid")  # a code is for one email
    refused(reset(client, new_email(), code, new), 403, "code_invalid")
    refused(reset(client, "not an email", code, new), 403, "code_invalid")
    refused(reset(client, user.email, "ZZZZZ-ZZZZZ", new), 403, "code_invalid")
    refused(reset(client, user.email, invite(client), new), 403, "code_invalid")  # an invite is no reset code
    refused(reset(client, user.email, stored_code(client, "reset", email=user.email, ttl=-1), new), 403, "code_invalid")
    refused(reset(client, user.email, code, "1234567"), 422, "weak_password")
    refused(reset(client, user.email, code, user.email), 422, "weak_password")
    assert code_row(client, code)["used_at"] is None and me(client, user.token).status_code == 200  # nothing changed so far

    done = signed_in(reset(client, f" {user.email.upper()} ", code.lower(), new))
    assert done.id == user.id and done.token != user.token and done.account["methods"] == ["password"]
    assert me(client, user.token).status_code == 401  # at once: no 30 seconds of the old token
    assert me(client, done.token).status_code == 200  # and the new one works at once
    refused(login(client, user.email, user.password), 401, "invalid_credentials")
    assert signed_in(login(client, user.email, new)).token == done.token

    refused(reset(client, user.email, code, new_password()), 403, "code_invalid")  # used
    refused(reset(client, user.email, spare, new_password()), 403, "code_invalid")  # the other codes of this email died with it
    assert code_row(client, spare)["used_at"] is not None
    signed_in(login(client, user.email, new))  # the refused resets changed nothing
    assert signed_in(reset(client, other.email, others_code, new_password())).id == other.id  # another email's code lives


def test_one_reset_code_used_twice_at_the_same_moment_resets_once(client, monkeypatch):
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    passwords = [new_password(), new_password()]
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(2) as threads:
        both = [threads.submit(reset, client, user.email, code, password) for password in passwords]
        wait_until(lambda: signin._hashing == 2)
        release.set()
        statuses = [reply.result().status_code for reply in both]
    assert sorted(statuses) == [200, 403]
    winner = passwords[statuses.index(200)]
    signed_in(login(client, user.email, winner))
    refused(login(client, user.email, passwords[1 - statuses.index(200)]), 401, "invalid_credentials")
    assert one(client, "select token_version from users where id = %s", (user.id,))["token_version"] == 2  # bumped once


def test_a_locked_email_is_still_reset_with_its_code_and_wrong_codes_lock_nothing(client):
    """The lock's own sentence sends the user here ("…or reset the password with a code from the
    Mac"), and anyone who knows an address can lock it: the reset code must stay the way out."""
    user = signup(client)
    for _ in range(5):
        refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(login(client, user.email, user.password), 429, "too_many_attempts")  # locked, even for the right password
    for _ in range(6):  # wrong codes are refused one by one and never counted: 50 random bits are not guessed
        refused(reset(client, user.email, secret(signin.new_code()), new_password()), 403, "code_invalid")
    code, new = stored_code(client, "reset", email=user.email), new_password()
    assert code_row(client, code)["used_at"] is None
    done = signed_in(reset(client, user.email, code, new))  # the code from the Mac works through the lock
    assert done.id == user.id and user.email not in signin._attempts  # and lifts it
    signed_in(login(client, user.email, new))

    other = signup(client)  # wrong reset codes lock nobody out of the password either
    for _ in range(6):
        refused(reset(client, other.email, secret(signin.new_code()), new_password()), 403, "code_invalid")
    signed_in(login(client, other.email, other.password))
    assert other.email not in signin._attempts


def test_a_reset_meets_a_full_hash_queue_with_busy(client, monkeypatch):
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    monkeypatch.setattr(signin, "_hashing", signin.HASH_WORKERS + signin.HASH_QUEUE)
    busy = refused(reset(client, user.email, code, new_password()), 429, "busy")
    assert busy.headers["retry-after"] == "2" and code_row(client, code)["used_at"] is None
    monkeypatch.setattr(signin, "_hashing", 0)
    signed_in(reset(client, user.email, code, new_password()))


def test_a_reset_code_does_not_open_a_disabled_account(client):
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    run(client, store.set_disabled, user.email, "", True)
    refused(reset(client, user.email, "ZZZZZ-ZZZZZ", new_password()), 403, "code_invalid")  # nothing, without the code
    new = new_password()
    refused(reset(client, user.email, code, new), 403, "account_disabled")
    row = one(client, "select password_hash, token_version from users where id = %s", (user.id,))
    assert code_row(client, code)["used_at"] is None and row["token_version"] == 2  # nothing was written (2: the disabling)
    run(client, store.set_disabled, user.email, "", False)
    refused(login(client, user.email, new), 401, "invalid_credentials")
    signed_in(reset(client, user.email, code, new))  # enabled again, the code is still good
    signed_in(login(client, user.email, new))


def test_the_first_password_of_a_google_account_comes_from_a_reset_code(client, providers):
    email, subject = new_email(), "google-" + uuid.uuid4().hex

    def google(**extra):
        nonce = fresh_nonce(client)
        return sign_in_with(client, "google", id_token(make_claims("google", nonce, sub=subject, email=email)), nonce, **extra)

    user = signed_in(google(invite_code=invite(client)), created=True)
    # The token alone adds no way to sign in: there is no current password to give.
    refused(client.post("/v1/me/password", headers=user.headers,
                        json={"current_password": "", "new_password": new_password()}), 409, "no_password")
    password = new_password()
    done = signed_in(reset(client, email, stored_code(client, "reset", email=email), password))
    assert done.id == user.id and done.account["methods"] == ["password", "google"]
    assert signed_in(login(client, email, password)).id == user.id
    assert signed_in(google()).token == done.token  # Google still opens the same account


# ----------------------------------------------------------------------------- the account

PASSWORD, ROTATE, DELETE = "/v1/me/password", "/v1/me/tokens/rotate", "/v1/me/delete"
BEARER_ROUTES = [("GET", "/v1/me"), ("PATCH", "/v1/me"), ("POST", PASSWORD), ("POST", ROTATE), ("POST", DELETE)]
DENIED = b'{"detail":"missing or invalid token"}'  # the token check's 401, as it was before accounts


def change_password(client, token: str, current: str, new: str):
    return client.post(PASSWORD, headers=bearer(token), json={"current_password": current, "new_password": new})


def delete_account(client, token: str, password: str | None):
    return client.post(DELETE, headers=bearer(token), json={"current_password": password})


def life(client, headers: dict) -> SimpleNamespace:
    """What a user leaves on the relay: a session, an answered ask with its photo, a question, an attempt."""
    session_id = new_session(client, headers)
    done = events(ask(client, headers, session_id))[-1][1]
    assert done["status"] == "answered"
    question_id = client.get(f"/v1/sessions/{session_id}", headers=headers).json()["asks"][0]["questions"][0]["id"]
    assert client.post("/v1/practice/attempts", headers=headers, json={"question_id": question_id, "given": "A"}).status_code == 200
    photo = one(client, "select images from asks where id = %s", (done["ask_id"],))["images"][0]["key"]
    assert run(client, store.get_image, photo) == JPEG
    return SimpleNamespace(session=session_id, ask=done["ask_id"], question=question_id, photo=photo)


def rows_left(client, user_id: str, left: SimpleNamespace) -> dict:
    return one(client, """
        select (select count(*) from users where id = %(user)s) as users,
               (select count(*) from sessions where id = %(session)s) as sessions,
               (select count(*) from asks where id = %(ask)s) as asks,
               (select count(*) from llm_calls where ask_id = %(ask)s) as llm_calls,
               (select count(*) from questions where id = %(question)s) as questions,
               (select count(*) from attempts where question_id = %(question)s) as attempts""",
               {"user": user_id, "session": left.session, "ask": left.ask, "question": left.question})


def photo_exists(client, key: str) -> bool:
    try:
        return run(client, store.get_image, key) == JPEG
    except Exception:  # botocore's NoSuchKey
        return False


def test_me_and_rename(client):
    user = signup(client)
    seen = me(client, user.token)
    assert seen.status_code == 200 and seen.json() == user.account and seen.headers["cache-control"] == "no-store"
    renamed = client.patch("/v1/me", headers=user.headers, json={"name": "  Countess Ada "})
    assert renamed.status_code == 200 and renamed.json() == user.account | {"name": "Countess Ada"}
    for bad in ("", "   ", "x" * 81, "a\tb", "evil\x1b[2J"):
        refused(client.patch("/v1/me", headers=user.headers, json={"name": bad}), 422, "invalid_name")
    assert me(client, user.token).json()["name"] == "Countess Ada"
    # users.name, what the relays log and what app.pair goes by, is not the display name
    assert one(client, "select name from users where id = %s", (user.id,))["name"] == f"acct-{uuid.UUID(user.id).hex[:8]}"
    assert signed_in(login(client, user.email, user.password)).token == user.token  # and a rename kills no token


def test_a_bad_token_gets_the_401_it_always_got(client):
    user, other, gone = signup(client), signup(client), signup(client)
    assert delete_account(client, gone.token, gone.password).status_code == 204
    fresh = signed_in(client.post(ROTATE, headers=user.headers))  # user.token is now a token of an old version
    uid = uuid.UUID(user.id).hex
    before_accounts = client.get("/v1/sessions")
    assert before_accounts.status_code == 401 and before_accounts.content == DENIED
    bad = [None, "", "Bearer", "Bearer ", "Basic dXNlcjpwYXNz", "Bearer not-a-token", fresh.token, f"Bearer {uid}",
           f"Bearer {uid}.", f"Bearer {uid}.{'0' * 64}", f"Bearer {user.token}", f"Bearer {gone.token}",
           f"Bearer {fresh.token}0", f"Bearer {uid}.{other.token.split('.')[1]}",  # this id, another user's signature
           "Bearer " + secret(config.make_token(uuid.uuid4(), 1)),  # signed with the relay's secret, for nobody
           f"Bearer {uid}.é".encode("latin-1")]
    body = {"name": "Mallory", "current_password": user.password, "new_password": new_password()}  # good for every route
    for method, path in BEARER_ROUTES:
        for authorization in bad:
            headers = {} if authorization is None else {"Authorization": authorization}
            denied = client.request(method, path, headers=headers, json=body)
            assert denied.status_code == 401 and denied.content == DENIED, (method, path, authorization)
            assert dict(denied.headers) == dict(before_accounts.headers)
        # the token comes first: a body is not even looked at
        for content, kind in ((b"x" * 20_000, "application/json"), (b"{}", "text/plain"), (b"[", "application/json")):
            denied = client.request(method, path, content=content, headers={"Content-Type": kind})
            assert denied.status_code == 401 and denied.content == DENIED
    assert "INFO relay.accounts auth route=rename status=401 user=-" in LOG
    assert me(client, fresh.token).json() == user.account  # and nothing happened
    assert signed_in(login(client, user.email, user.password)).token == fresh.token


def test_a_new_password_needs_the_current_one_and_signs_out_every_other_device(client):
    user = signup(client)
    new = secret("Ｎｅｗ-pass-１２３")  # stored NFKC-normalised, like every password
    refused(change_password(client, user.token, new_password(), new), 403, "wrong_password")
    refused(change_password(client, user.token, "", new), 403, "wrong_password")
    refused(change_password(client, user.token, user.password, "1234567"), 422, "weak_password")
    refused(change_password(client, user.token, user.password, user.email.upper()), 422, "weak_password")
    refused(change_password(client, user.token, new_password(), "1234567"), 422, "weak_password")  # costs no hash
    assert me(client, user.token).status_code == 200  # nothing changed so far
    assert signed_in(login(client, user.email, user.password)).token == user.token

    done = signed_in(change_password(client, user.token, user.password, new))
    assert done.id == user.id and done.token != user.token and done.account == user.account
    assert me(client, user.token).status_code == 401  # at once: the row the token check remembered is dropped
    assert me(client, done.token).status_code == 200  # and the new token works at once
    assert change_password(client, user.token, new, user.password).status_code == 401  # the old token changes nothing back
    refused(login(client, user.email, user.password), 401, "invalid_credentials")
    assert signed_in(login(client, user.email, secret("New-pass-123"))).token == done.token
    again = signed_in(change_password(client, done.token, secret("New-pass-123"), new_password()))  # typed in ASCII this time
    assert again.token not in (user.token, done.token) and me(client, done.token).status_code == 401


def test_five_wrong_current_passwords_lock_that_user_and_only_that_user(client):
    user, other = signup(client), signup(client)
    for n in range(5):  # the two routes that ask for the current password share one count
        wrong = (change_password(client, user.token, new_password(), new_password()) if n % 2
                 else delete_account(client, user.token, new_password()))
        refused(wrong, 403, "wrong_password")
    locked = refused(change_password(client, user.token, user.password, new_password()), 429, "too_many_attempts")
    assert 895 <= int(locked.headers["retry-after"]) <= 900
    refused(delete_account(client, user.token, user.password), 429, "too_many_attempts")  # even with the right one
    assert me(client, user.token).status_code == 200  # still signed in, nothing changed
    signed_in(login(client, user.email, user.password))  # the count is the user's, not the email's
    signed_in(change_password(client, other.token, other.password, new_password()))  # nobody else is locked

    signin._attempts.clear()
    refused(delete_account(client, user.token, None), 403, "wrong_password")  # no password given: no guess counted
    assert user.id not in signin._attempts
    for _ in range(4):
        refused(change_password(client, user.token, new_password(), new_password()), 403, "wrong_password")
    signed_in(change_password(client, user.token, user.password, new_password()))  # the right one clears the count
    assert user.id not in signin._attempts


def test_rotate_signs_out_everywhere(client):
    user = signup(client)
    token = user.token
    for content in (None, b"{}", b"not even JSON"):  # no body is asked for, and none is read as anything
        done = signed_in(client.post(ROTATE, headers=bearer(token), content=content))
        assert done.id == user.id and done.token != token and done.account == user.account
        assert me(client, token).status_code == 401 and me(client, done.token).status_code == 200  # both at once
        assert client.post(ROTATE, headers=bearer(token)).status_code == 401
        assert signed_in(login(client, user.email, user.password)).token == done.token  # the password is what it was
        token = done.token
    assert one(client, "select token_version from users where id = %s", (user.id,))["token_version"] == 4


def test_a_row_read_before_a_version_bump_is_not_remembered_after_it(client, monkeypatch):
    """A request's token check reads the user row, a rotate lands, the read comes back: the old row."""
    user = signup(client)
    read, release, real = threading.Event(), threading.Event(), store.get_user

    async def held_once(user_id):
        row = await real(user_id)
        if not read.is_set():  # the first read: version 1, held back until the rotate is over
            read.set()
            while not release.is_set():
                await asyncio.sleep(0.005)
        return row

    monkeypatch.setattr(store, "get_user", held_once)
    with ThreadPoolExecutor(1) as thread:
        in_flight = thread.submit(me, client, user.token)
        assert read.wait(5)
        fresh = signed_in(client.post(ROTATE, headers=user.headers))
        release.set()
        assert in_flight.result().status_code == 200  # in flight with a token that was good when it was read
    assert me(client, user.token).status_code == 401  # not 30 more seconds of the old token
    assert me(client, fresh.token).status_code == 200  # and not 30 seconds without the new one


def test_deleting_the_account_removes_its_rows_and_its_photos(client, monkeypatch):
    monkeypatch.setattr(accounts, "SWEEP_AFTER_S", 0.3)
    user, bystander = signup(client), signup(client)
    mine, theirs = life(client, user.headers), life(client, bystander.headers)
    reset_code = stored_code(client, "reset", email=user.email)
    everything = {"users": 1, "sessions": 1, "asks": 1, "llm_calls": 1, "questions": 1, "attempts": 1}

    # The token alone does not delete an account that has a password.
    for body in ({}, {"json": {}}, {"json": {"current_password": None}}, {"json": {"current_password": ""}},
                 {"json": {"current_password": new_password()}}, {"json": {"current_password": bystander.password}}):
        refused(client.post(DELETE, headers=user.headers, **body), 403, "wrong_password")
    assert rows_left(client, user.id, mine) == everything and photo_exists(client, mine.photo)

    # An ask that was in flight on the Rust relay uploads its photo after the first sweep.
    late = store.image_key(uuid.UUID(mine.session), uuid.uuid4(), 1)
    sweeps, real = [], store.delete_photos

    async def sweep(sessions):
        await real(sessions)
        sweeps.append((time.monotonic(), [str(session) for session in sessions]))
        if len(sweeps) == 1:
            await asyncio.to_thread(partial(store.s3().put_object, Bucket=config.S3_BUCKET, Key=late, Body=JPEG))

    monkeypatch.setattr(store, "delete_photos", sweep)
    gone = delete_account(client, user.token, user.password)
    assert gone.status_code == 204 and gone.content == b"" and gone.headers["cache-control"] == "no-store"
    assert len(sweeps) == 1 and len(accounts._sweeps) == 1  # the reply does not wait for the second sweep
    wait_until(lambda: len(sweeps) == 2 and not accounts._sweeps)
    assert [sessions for _, sessions in sweeps] == [[mine.session]] * 2 and sweeps[1][0] - sweeps[0][0] >= 0.3
    assert not photo_exists(client, mine.photo) and not photo_exists(client, late)
    assert rows_left(client, user.id, mine) == dict.fromkeys(everything, 0)
    assert one(client, "select count(*) as n from auth_codes where email = %s", (user.email,))["n"] == 0

    assert me(client, user.token).status_code == 401  # at once
    assert client.get("/v1/sessions", headers=user.headers).status_code == 401
    assert delete_account(client, user.token, user.password).status_code == 401
    unknown = refused(login(client, new_email(), user.password), 401, "invalid_credentials")
    assert refused(login(client, user.email, user.password), 401, "invalid_credentials").content == unknown.content

    # The address is free again, and what was left of the old account opens nothing in the new one.
    reborn = signup(client, email=user.email)
    assert reborn.id != user.id and me(client, user.token).status_code == 401
    refused(reset(client, user.email, reset_code, new_password()), 403, "code_invalid")
    assert client.get("/v1/sessions", headers=reborn.headers).json() == []

    assert me(client, bystander.token).json() == bystander.account  # nobody else lost anything
    assert rows_left(client, bystander.id, theirs) == everything and photo_exists(client, theirs.photo)
    monkeypatch.setattr(store, "delete_photos", real)
    assert delete_account(client, reborn.token, reborn.password).status_code == 204
    assert not accounts._sweeps  # no session: nothing to sweep later


def test_an_account_is_deleted_even_when_the_photo_store_is_down(client, monkeypatch):
    user = signup(client)
    mine = life(client, user.headers)

    async def down(sessions):
        raise ConnectionError("photo store down")

    monkeypatch.setattr(accounts, "SWEEP_AFTER_S", 0.0)
    monkeypatch.setattr(store, "delete_photos", down)
    assert delete_account(client, user.token, user.password).status_code == 204
    assert rows_left(client, user.id, mine)["users"] == 0 and me(client, user.token).status_code == 401
    wait_until(lambda: not accounts._sweeps)
    assert sum(line.startswith("ERROR relay.accounts account delete: photos not deleted") for line in LOG[-8:]) == 2
    monkeypatch.undo()
    run(client, store.delete_photos, [uuid.UUID(mine.session)])  # leave the bucket as it was found


def test_users_cannot_read_or_change_each_other(client):
    ada, bob = signup(client, name="Ada"), signup(client, name="Bob")
    bobs = life(client, bob.headers)
    assert me(client, ada.token).json() == ada.account and me(client, bob.token).json() == bob.account
    # Every account route acts on the caller's own account: there is no id to swap. What Ada's token can try:
    assert client.patch("/v1/me", headers=ada.headers, json={"name": "Mallory"}).json()["id"] == ada.id
    refused(change_password(client, ada.token, bob.password, new_password()), 403, "wrong_password")  # Bob's password
    refused(delete_account(client, ada.token, bob.password), 403, "wrong_password")
    assert me(client, f"{uuid.UUID(bob.id).hex}.{ada.token.split('.')[1]}").status_code == 401  # Bob's id, her signature
    assert client.get(f"/v1/sessions/{bobs.session}", headers=ada.headers).status_code == 404
    assert client.get(f"/v1/questions/{bobs.question}/image", headers=ada.headers).status_code == 404
    assert client.post("/v1/practice/attempts", headers=ada.headers,
                       json={"question_id": bobs.question, "given": "A"}).status_code == 404
    assert client.get("/v1/sessions", headers=ada.headers).json() == []
    assert client.get("/v1/questions", headers=ada.headers).json() == []

    password = ada.password
    ada = signed_in(client.post(ROTATE, headers=ada.headers))  # Ada signs out everywhere, then deletes her account
    assert me(client, bob.token).json() == bob.account
    assert delete_account(client, ada.token, password).status_code == 204
    assert me(client, bob.token).json() == bob.account  # Bob: same name, same token, same data
    assert rows_left(client, bob.id, bobs)["attempts"] == 1 and photo_exists(client, bobs.photo)
    assert signed_in(login(client, bob.email, bob.password)).token == bob.token


def test_a_user_made_by_app_pair_still_works(client):
    name = "pair-" + uuid.uuid4().hex[:8]

    def pair_token() -> str:
        made = cli("--name", name, "--print-token", module="app.pair")
        assert made.returncode == 0, made.stderr
        secret(made.stdout.strip().split(".")[1])
        return secret(made.stdout.strip())

    token = pair_token()
    account = me(client, token).json()
    assert account == {"id": account["id"], "name": name, "email": None, "methods": [], "passkeys": [],
                       "created_at": account["created_at"]} and STAMP.fullmatch(account["created_at"])
    mine = life(client, bearer(token))  # the routes it always used
    assert client.get("/v1/sessions", headers=bearer(token)).json()[0]["id"] == mine.session

    renamed = client.patch("/v1/me", headers=bearer(token), json={"name": "Grace Hopper"})
    assert renamed.status_code == 200 and renamed.json() == account | {"name": "Grace Hopper"}
    assert pair_token() == token  # app.pair still finds it by its name, and its token is the same
    # It has no way to sign in, and its token adds none.
    refused(change_password(client, token, "", new_password()), 409, "no_password")
    refused(change_password(client, token, new_password(), new_password()), 409, "no_password")

    fresh = signed_in(client.post(ROTATE, headers=bearer(token)))
    assert fresh.account == account | {"name": "Grace Hopper"} and me(client, token).status_code == 401
    assert pair_token() == fresh.token  # pairing again hands out the token of the new version
    assert client.post(DELETE, headers=fresh.headers).status_code == 204  # no password to ask for: the token is enough
    assert me(client, fresh.token).status_code == 401 and not photo_exists(client, mine.photo)
    assert rows_left(client, account["id"], mine) == dict.fromkeys(("users", "sessions", "asks", "llm_calls", "questions", "attempts"), 0)


# --------------------------------------------------------------------------- request bodies

GOOD_BODY = {  # every field a string, as each route asks; what the values are does not matter here
    ("POST", "/v1/auth/email/login"): ("email", "password"),
    ("POST", SIGNUP): ("email", "password", "name", "invite_code"),
    ("POST", RESET): ("email", "code", "password"),
    ("POST", "/v1/auth/apple"): ("identity_token", "nonce"),
    ("POST", "/v1/auth/google"): ("id_token", "nonce"),
    ("PATCH", "/v1/me"): ("name",),
    ("POST", PASSWORD): ("current_password", "new_password"),
    ("POST", DELETE): (),
}
OPTIONAL = {("POST", "/v1/auth/apple"): ("name", "invite_code"), ("POST", "/v1/auth/google"): ("invite_code",),
            ("POST", DELETE): ("current_password",)}
JSON = {"Content-Type": "application/json"}


@pytest.mark.parametrize("method, path", list(GOOD_BODY))
def test_a_body_that_cannot_be_read_is_refused_in_the_one_error_shape(client, providers, method, path):
    user = signup(client)
    required, optional = GOOD_BODY[method, path], OPTIONAL.get((method, path), ())
    good = dict.fromkeys(required, "x")

    def send(content, headers=JSON):
        return client.request(method, path, content=content, headers={**user.headers, **headers})

    def not_about_the_body(response):  # the route went on to look at what the fields say
        assert response.status_code not in (413, 415) and response.json().get("code") != "invalid_request", response.text

    # 413: over 16 KiB, whether the length is announced or the body comes in pieces
    refused(send(b" " * (16 * 1024 + 1)), 413, "too_large")
    refused(send(iter([b" " * 9000, b" " * 9000])), 413, "too_large")
    refused(send(b"x" * 20_000, {"Content-Type": "text/plain"}), 413, "too_large")  # the size comes before the type
    not_about_the_body(send(json.dumps(good | {"padding": "p" * 16_000}).ljust(16 * 1024).encode()))  # exactly 16 KiB

    # 415: a body that is there and is not application/json. Parameters and case do not count.
    for kind in ({}, {"Content-Type": "text/plain"}, {"Content-Type": "application/x-www-form-urlencoded"},
                 {"Content-Type": "application/jsonx"}):
        refused(send(json.dumps(good).encode(), kind), 415, "unsupported_media_type")
    for kind in ("application/json; charset=utf-8", "Application/JSON", " application/json ;x=y"):
        not_about_the_body(send(json.dumps(good).encode(), {"Content-Type": kind}))

    # 422 invalid_request: never FastAPI's list. An empty body means {} and needs no Content-Type.
    for content in (b"not JSON", b"[]", b'"text"', b"null", b"5", b"{", b"\xff\xfe", b'{"a": NaN, }',
                    json.dumps([good]).encode()):
        refused(send(content), 422, "invalid_request")
    for name in required:
        refused(send(json.dumps({key: value for key, value in good.items() if key != name}).encode()), 422, "invalid_request")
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
    user = signup(client)
    for content, headers in ((None, {}), (b"", {"Content-Type": "text/plain"}), (b"{}", JSON), (b"{}", {})):
        made = client.post("/v1/auth/challenge", content=content, headers=headers)
        assert made.status_code == 200 and set(made.json()) == {"nonce", "expires_in"} and made.json()["expires_in"] == 600
        assert len(secret(made.json()["nonce"])) == 54 and made.headers["cache-control"] == "no-store"
    for path in ("/v1/auth/challenge", ROTATE):
        refused(client.post(path, content=b" " * 20_000, headers=user.headers), 413, "too_large")
    assert me(client, user.token).status_code == 200  # the refused rotate rotated nothing


# ----------------------------------------------------------- changes from another process


def behind_the_back(client, user_id: str, change: str) -> None:
    """What app.account and app.pair do from their own process: the row changes, nobody calls forget()."""
    assert one(client, f"update users set {change} where id = %s returning id", (user_id,))


def count_reads(monkeypatch) -> list:
    reads, real = [], store.get_user

    async def counted(user_id):
        reads.append(user_id)
        await asyncio.sleep(0.02)  # long enough for requests that came together to pile up behind it
        return await real(user_id)

    monkeypatch.setattr(store, "get_user", counted)
    return reads


def test_a_new_token_made_by_another_process_works_on_the_next_request(client, monkeypatch):
    user = signup(client)
    uid = uuid.UUID(user.id)
    assert me(client, user.token).status_code == 200  # the token check now remembers version 1 for 30 s
    reads = count_reads(monkeypatch)
    behind_the_back(client, user.id, "token_version = token_version + 1")
    new = secret(config.make_token(uid, 2))
    assert me(client, new).status_code == 200 and reads == [uid]  # not 30 s later: the refusal made the relay look
    assert me(client, user.token).status_code == 401  # and what it read killed the old token
    assert me(client, new).status_code == 200 and reads == [uid]

    # A flood of tokens that will never verify costs one read a second, not one each.
    forged = bearer(f"{uid.hex}.{'0' * 64}")
    for _ in range(200):
        assert client.get("/v1/me", headers=forged).status_code == 401
    assert reads == [uid]
    users._rechecked[uid] -= users.RECHECK_EVERY_S  # a second later
    for _ in range(50):
        assert client.get("/v1/me", headers=forged).status_code == 401
    assert reads == [uid, uid]
    assert me(client, new).status_code == 200 and list(users._rechecked) == [uid]


def test_requests_that_arrive_together_share_the_one_new_read(client, monkeypatch):
    user = signup(client)
    uid = uuid.UUID(user.id)
    assert me(client, user.token).status_code == 200
    behind_the_back(client, user.id, "token_version = token_version + 1")
    new = "Bearer " + secret(config.make_token(uid, 2))
    reads = count_reads(monkeypatch)

    async def together():
        return await asyncio.gather(*(users.current_user(new) for _ in range(100)))

    assert run(client, together) == [users.User(uid, f"acct-{uid.hex[:8]}")] * 100 and reads == [uid]


def test_disable_waits_for_the_remembered_row_and_enable_does_not(client, monkeypatch):
    name = "pair-" + uuid.uuid4().hex[:8]
    row = run(client, store.upsert_user, name)
    uid, token = row["id"], secret(config.make_token(row["id"], row["token_version"]))
    assert me(client, token).status_code == 200
    behind_the_back(client, str(uid), "revoked_at = now()")
    # ponytail (users.py): nothing makes the relay doubt a token its remembered row accepts, so a
    # disable from the command line takes up to 30 s.
    assert me(client, token).status_code == 200
    at, remembered = users._user_cache[uid]
    users._user_cache[uid] = (at - users.USER_CACHE_S, remembered)  # 30 s later
    reads = count_reads(monkeypatch)
    assert me(client, token).status_code == 401 and reads == [uid]
    assert me(client, token).status_code == 401 and reads == [uid, uid]  # refused by a remembered row: one more look
    assert me(client, token).status_code == 401 and reads == [uid, uid]  # and no third inside the second
    behind_the_back(client, str(uid), "revoked_at = null")
    assert me(client, token).status_code == 401  # still inside that second
    users._rechecked[uid] -= users.RECHECK_EVERY_S
    assert me(client, token).status_code == 200 and reads == [uid] * 3  # enabled: the next look says so, not 30 s later
    assert me(client, token).status_code == 200 and reads == [uid] * 3


# ---------------------------------------------------------------------------------- history


def test_a_session_nobody_asked_in_is_not_history(client):
    user = signup(client)
    asked = life(client, user.headers).session
    empty = [new_session(client, user.headers) for _ in range(55)]  # the app opens one at every launch
    listed = client.get("/v1/sessions", headers=user.headers).json()
    assert [row["id"] for row in listed] == [asked] and listed[0]["asks"] == 1
    assert client.get(f"/v1/sessions/{empty[-1]}", headers=user.headers).status_code == 200  # it exists, it is just not history
    later = empty[-1]
    assert events(ask(client, user.headers, later))[-1][1]["status"] == "answered"
    assert [row["id"] for row in client.get("/v1/sessions", headers=user.headers).json()] == [later, asked]


# ----------------------------------------------------------------------------- command line


def ran(done: subprocess.CompletedProcess) -> str:
    assert done.returncode == 0, done.stderr
    return done.stdout


def failed(done: subprocess.CompletedProcess, *said: str) -> None:
    assert done.returncode == 1 and done.stdout == "" and all(text in done.stderr for text in said), done


def printed_code(out: str) -> str:
    codes = set(CODE.findall(out))
    assert len(codes) == 1, out
    return secret(codes.pop())


def codes_stored(client) -> int:
    return one(client, "select count(*) as n from auth_codes")["n"]


def test_cli_invite_prints_a_code_that_makes_one_account(client):
    out = ran(cli("invite", "--url", "https://mac.example.ts.net/"))
    code = printed_code(out)
    assert f"Invite code: {code}\n" in out and "\u2588" in out  # the QR code, drawn in blocks
    assert f"\n  askrelay://account?url=https%3A%2F%2Fmac.example.ts.net&invite={code}\n" in out
    assert f"\n  http://localhost:8000/#invite={code}\n" in out  # the Mac's page fills the code in from this
    row = code_row(client, code)
    assert row["kind"] == "invite" and row["email"] is None and row["used_at"] is None
    assert 24 * 3600 - 120 < row["seconds_left"] <= 24 * 3600
    assert one(client, "select count(*) as n from auth_codes where code_hash = %s or code_hash = %s",
               (code, signin.normalize_code(code)))["n"] == 0  # stored hashed
    made = signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 201, created=True)
    assert me(client, made.token).status_code == 200
    refused(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 403, "invite_invalid")

    # default --url: PUBLIC_URL, percent-encoded the way app.pair does it
    assert "askrelay://account?url=" + config.PUBLIC_URL.replace(":", "%3A").replace("/", "%2F") + "&invite=" in ran(cli("invite"))


def test_cli_invite_can_be_bound_to_an_email_and_given_a_lifetime(client):
    email = new_email()
    out = ran(cli("invite", "--email", f" {email.upper()} ", "--hours", "0.5"))
    code = printed_code(out)
    assert f"for {email!r}" in out and "0.5 hour(s)" in out
    row = code_row(client, code)
    assert row["email"] == email and 1800 - 120 < row["seconds_left"] <= 1800
    refused(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 403, "invite_invalid")  # another email
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=code, email=email)), 201, created=True)

    before = codes_stored(client)
    failed(cli("invite", "--email", "not-an-email"), "not an email address: 'not-an-email'")
    failed(cli("invite", "--email", "a\x1b[31m@b.co"), "'a\\x1b[31m@b.co'")  # echoed escaped, never raw
    failed(cli("invite", "--hours", "0"), "--hours")
    failed(cli("invite", "--hours", "-3"), "--hours")
    assert codes_stored(client) == before
    assert cli().returncode == 2 and cli("invite", "--hours", "soon").returncode == 2 and cli("forget").returncode == 2


def test_cli_reset_prints_a_code_for_an_account_that_exists(client):
    user = signup(client)
    before = codes_stored(client)
    failed(cli("reset", new_email()), "no account with the email")
    failed(cli("reset", "not-an-email"), "not an email address")
    assert codes_stored(client) == before

    out = ran(cli("reset", user.email.upper(), "--url", "http://my-mac.local:8000"))
    code = printed_code(out)
    assert f"Reset code for {user.email!r}: {code}\n" in out and "\u2588" in out
    link = f"askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&reset={code}&email={user.email.replace('@', '%40')}"
    assert f"\n  {link}\n" in out
    row = code_row(client, code)
    assert row["kind"] == "reset" and row["email"] == user.email and 3600 - 120 < row["seconds_left"] <= 3600
    password = new_password()
    fresh = signed_in(reset(client, user.email, code, password))
    assert fresh.id == user.id and me(client, user.token).status_code == 401
    assert signed_in(login(client, user.email, password)).token == fresh.token
    refused(reset(client, user.email, code, new_password()), 403, "code_invalid")  # once

    ran(cli("disable", user.email))
    before = codes_stored(client)
    failed(cli("reset", user.email), "is disabled")  # a code that would open nothing is not made
    assert codes_stored(client) == before


def test_cli_list_shows_every_user_and_prints_no_name_raw(client, providers):
    ada = signup(client, name="Ada O'Lovelace \"the first\"")  # a display name is printable (signup checks), quotes included
    hostile = "pair-\x1b[2J\n" + uuid.uuid4().hex[:6]  # app.pair takes any name: an escape sequence, a new line
    run(client, store.upsert_user, hostile)
    nonce = fresh_nonce(client)
    claims = make_claims("google", nonce)
    google = signed_in(sign_in_with(client, "google", id_token(claims), nonce, invite_code=invite(client)), created=True)
    off = signup(client)
    ran(cli("disable", off.email))

    out = ran(cli("list"))
    lines = out.splitlines()
    assert lines[-1] == f"{one(client, 'select count(*) as n from users')['n']} user(s)" and len(lines) == int(lines[-1].split()[0]) + 1
    assert "\x1b" not in out and "scrypt$" not in out and all(line.isprintable() for line in lines)

    def line_of(text: str) -> str:
        found = [line for line in lines if text in line]
        assert len(found) == 1, (text, found)
        return found[0]

    name = f"acct-{uuid.UUID(ada.id).hex[:8]}"
    assert line_of(repr(name)).split("  ")[:5] == [repr(name), f"email={ada.email!r}", f"name={ada.account['name']!r}",
                                                    "sign-in=password", "active"]
    assert line_of(repr(hostile)).split("  ")[1:5] == ["email=-", "name=-", "sign-in=pairing token only", "active"]
    assert "sign-in=google  active" in line_of(repr(google.email))
    assert "sign-in=password  DISABLED" in line_of(repr(off.email))
    assert re.fullmatch(r".*  since \d{4}-\d\d-\d\d", line_of(repr(name)))


def test_cli_disable_and_enable(client):
    user, bystander = signup(client), signup(client)
    name = f"acct-{uuid.UUID(user.id).hex[:8]}"
    assert me(client, user.token).status_code == 200
    failed(cli("disable", new_email()), "no user with the email or the name")
    failed(cli("enable", "nobody-" + uuid.uuid4().hex), "no user with the email or the name")

    out = ran(cli("disable", f" {user.email.upper()} "))  # by email, typed loosely
    assert out.startswith(f"disabled: {name!r} ({user.email!r}).") and "within 30 seconds" in out
    row = one(client, "select token_version, revoked_at from users where id = %s", (user.id,))
    assert row["token_version"] == 2 and row["revoked_at"] is not None
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(login(client, user.email, user.password), 403, "account_disabled")
    assert me(client, user.token).status_code == 401
    assert me(client, secret(config.make_token(uuid.UUID(user.id), 2))).status_code == 401  # nor the token of the new version
    refused(reset(client, user.email, stored_code(client, "reset", email=user.email), new_password()), 403, "account_disabled")

    out = ran(cli("enable", name))  # by the name `list` shows
    assert out.startswith(f"enabled: {name!r} ({user.email!r}).")
    back = signed_in(login(client, user.email, user.password))
    assert back.id == user.id and back.token != user.token and me(client, back.token).status_code == 200
    assert me(client, user.token).status_code == 401  # what it had before stays dead
    assert me(client, bystander.token).json() == bystander.account

    # A user made by app.pair, by its name. Its new token works at once, whatever this relay remembers.
    paired = "pair-" + uuid.uuid4().hex[:8]
    token = secret(ran(cli("--name", paired, "--print-token", module="app.pair")).strip())
    assert me(client, token).status_code == 200
    assert ran(cli("disable", paired)).startswith(f"disabled: {paired!r} (-).")
    at, remembered = users._user_cache[uuid.UUID(token[:32])]
    users._user_cache[uuid.UUID(token[:32])] = (at - users.USER_CACHE_S, remembered)  # 30 s later
    assert me(client, token).status_code == 401
    assert "app.pair" in ran(cli("enable", paired))
    again = secret(ran(cli("--name", paired, "--print-token", module="app.pair")).strip())
    assert again != token and me(client, again).status_code == 200 and me(client, token).status_code == 401


def test_purge_deletes_the_codes_that_expired_more_than_a_day_ago(client):
    user = signup(client)
    kept_session = life(client, user.headers)
    old = [stored_code(client, kind, email=user.email, ttl=-86400 - 60) for kind in ("invite", "reset")]
    app_code = secret(uuid.uuid4().hex)
    run(client, partial(store.insert_code, signin.hash_code(app_code), "app", -86400 - 60, user_id=uuid.UUID(user.id)))
    used = invite(client)
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=used)), 201, created=True)
    recent = [stored_code(client, "invite", ttl=-86400 + 60), stored_code(client, "reset", email=user.email, ttl=-1),
              stored_code(client, "invite", ttl=3600), used]
    old_count = one(client, "select count(*) as n from auth_codes where expires_at < now() - interval '1 day'")["n"]
    assert old_count >= 3

    assert f"deleted {old_count} expired code(s)" in ran(cli(module="app.purge"))
    assert [code_row(client, code) for code in old] == [None, None]
    assert one(client, "select count(*) as n from auth_codes where kind = 'app' and user_id = %s", (user.id,))["n"] == 0
    assert all(code_row(client, code) for code in recent)  # expired less than a day ago, live, or used and not yet old
    assert "deleted 0 expired code(s)" in ran(cli(module="app.purge"))
    # one session, now: the codes are not its business
    stale = stored_code(client, "invite", ttl=-2 * 86400)
    out = ran(cli("--session", str(uuid.uuid4()), module="app.purge"))
    assert "expired code" not in out and code_row(client, stale)
    assert rows_left(client, user.id, kept_session)["sessions"] == 1 and photo_exists(client, kept_session.photo)


# -------------------------------------------------------------------------------- passkeys

PASSKEY_OPTIONS, PASSKEY_LOGIN, EXCHANGE = "/v1/auth/passkey/options", "/v1/auth/passkey/login", "/v1/auth/exchange"
NEW_PASSKEY, MY_PASSKEYS, APP_CODE = "/v1/me/passkeys/options", "/v1/me/passkeys", "/v1/me/app-code"
LOCAL = "http://localhost:8000"  # where the browser on the Mac has the page
UP, UV, AT = 0x01, 0x04, 0x40  # authenticator flags: user present, user verified, credential data attached
SPKI = (serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
RSA_PASSKEY = rsa.generate_private_key(65537, 2048)


def unb64url(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class Authenticator:
    """A passkey authenticator in software: what the browser and Touch ID hand the page, built
    by hand with a real key and a real signature, so a test can get exactly one thing wrong."""

    def __init__(self, origin: str = LOCAL, key=None, counts: bool = True) -> None:
        self.origin, self.key, self.counts = origin, key or ec.generate_private_key(ec.SECP256R1()), counts
        self.id, self.count, self.user_handle = uuid.uuid4().bytes + uuid.uuid4().bytes, 0, None

    @property
    def credential_id(self) -> str:
        return b64url(self.id)

    @property
    def alg(self) -> int:
        return -7 if isinstance(self.key, ec.EllipticCurvePrivateKey) else -257

    def sign(self, message: bytes) -> bytes:
        if self.alg == -7:
            return self.key.sign(message, ec.ECDSA(hashes.SHA256()))
        return self.key.sign(message, padding.PKCS1v15(), hashes.SHA256())

    def client_data(self, kind: str, challenge: str, origin: str | None) -> bytes:
        return json.dumps({"type": kind, "challenge": challenge, "origin": origin or self.origin, "crossOrigin": False},
                          separators=(",", ":")).encode()

    def data(self, flags: int, rp_id: str | None, count: int | None, attested: bytes | None = None) -> bytes:
        rp_id = rp_id or re.fullmatch(r"https?://([^:/]+)(:\d+)?", self.origin)[1]
        head = hashlib.sha256(rp_id.encode()).digest() + bytes([flags]) + (self.count if count is None else count).to_bytes(4, "big")
        if attested is None:
            return head
        return head + bytes(16) + len(attested).to_bytes(2, "big") + attested + b"\xa5 the COSE key: not read"

    def create(self, options: dict, name: str = "Touch ID", **wrong) -> dict:
        """The body of route 17 for the options of route 16. `wrong` replaces one part: type,
        challenge, origin, rp_id, flags, inner_id, authenticator_data, public_key, alg, id."""
        self.user_handle, self.count = unb64url(options["user"]["id"]), int(self.counts)
        client = self.client_data(wrong.get("type", "webauthn.create"), wrong.get("challenge", options["challenge"]),
                                  wrong.get("origin"))
        data = self.data(wrong.get("flags", UP | UV | AT), wrong.get("rp_id"), None, wrong.get("inner_id", self.id))
        return {"name": name, "id": wrong.get("id", self.credential_id), "client_data_json": b64url(client),
                "authenticator_data": b64url(wrong.get("authenticator_data", data)),
                "public_key": b64url(wrong.get("public_key", self.key.public_key().public_bytes(*SPKI))),
                "public_key_alg": wrong.get("alg", self.alg)}

    def get(self, options: dict, **wrong) -> dict:
        """The body of route 9 for the options of route 8. `wrong` replaces one part: type,
        challenge, origin, rp_id, flags, count, signer, signature (a function of the right one),
        after_signing (a function of the authenticator data), user_handle, id."""
        self.count += int(self.counts)
        client = self.client_data(wrong.get("type", "webauthn.get"), wrong.get("challenge", options["challenge"]),
                                  wrong.get("origin"))
        data = self.data(wrong.get("flags", UP | UV), wrong.get("rp_id"), wrong.get("count"))
        signature = wrong.get("signer", self).sign(data + hashlib.sha256(client).digest())
        body = {"id": wrong.get("id", self.credential_id), "client_data_json": b64url(client),
                "authenticator_data": b64url(wrong.get("after_signing", bytes)(data)),
                "signature": b64url(wrong.get("signature", bytes)(signature))}
        handle = wrong.get("user_handle", self.user_handle)
        return body if handle is DROP else body | {"user_handle": handle if handle is None else b64url(handle)}


def new_passkey_options(client, user, *, origin: str | None = LOCAL, password: str | None = None):
    return client.post(NEW_PASSKEY, json={"current_password": user.password if password is None else password},
                       headers=user.headers | ({"Origin": origin} if origin else {}))


def register_challenge(client, user) -> dict:
    options = new_passkey_options(client, user)
    assert options.status_code == 200, options.text
    secret(options.json()["challenge"])
    return options.json()


def send_passkey(client, user, body: dict, origin: str | None = LOCAL):
    return client.post(MY_PASSKEYS, json=body, headers=user.headers | ({"Origin": origin} if origin else {}))


def with_passkey(client, user=None, **device) -> tuple[SimpleNamespace, Authenticator]:
    """A user with one passkey on a new authenticator."""
    user, key = user or signup(client), Authenticator(**device)
    added = send_passkey(client, user, key.create(register_challenge(client, user)), key.origin)
    assert added.status_code == 201, added.text
    return user, key


def passkey_challenge(client, origin: str = LOCAL) -> dict:
    options = client.post(PASSKEY_OPTIONS, headers={"Origin": origin})
    assert options.status_code == 200, options.text
    secret(options.json()["challenge"])
    return options.json()


def passkey_login(client, body: dict):
    return client.post(PASSKEY_LOGIN, json=body)


def passkey_row(client, key: Authenticator) -> dict | None:
    return one(client, "select * from passkeys where credential_id = %s", (key.credential_id,))


def test_passkeys_work_at_public_url_and_at_localhost_and_nowhere_else(client, monkeypatch):
    monkeypatch.setattr(config, "PUBLIC_URL", "https://My-Mac.tail1234.ts.net/")
    assert signin.public_origin() == "https://my-mac.tail1234.ts.net"
    allowed = {"https://my-mac.tail1234.ts.net": "my-mac.tail1234.ts.net", "https://my-mac.tail1234.ts.net:443": "my-mac.tail1234.ts.net",
               "http://localhost": "localhost", LOCAL: "localhost", "http://localhost:51234": "localhost"}
    for origin, rp_id in allowed.items():
        options = client.post(PASSKEY_OPTIONS, headers={"Origin": origin})
        assert options.status_code == 200 and options.headers["cache-control"] == "no-store", origin
        body = options.json()
        assert set(body) == {"challenge", "rp_id", "timeout_ms"} and body["rp_id"] == rp_id and body["timeout_ms"] == 120_000
        assert len(body["challenge"]) == 54 and signin.challenge_ok(secret(body["challenge"]), "passkey")
    nowhere = [None, "", "null", "http://127.0.0.1:8000", "http://[::1]:8000", "https://localhost", "https://localhost:8000",
               "http://my-mac.tail1234.ts.net", "https://my-mac.tail1234.ts.net:8443", "https://evil.example",
               "https://my-mac.tail1234.ts.net.evil.example", "http://localhost.evil.example:8000", LOCAL + "/",
               LOCAL + "/page", "http://user@localhost:8000", "http://evil.example#http://localhost", "localhost:8000",
               "http://my-mac.local:8000", "https://" + "a" * 120 + ".example"]
    for origin in nowhere:
        assert signin.passkey_rp_id(origin) is None, origin
        said = refused(client.post(PASSKEY_OPTIONS, headers={"Origin": origin} if origin is not None else {}),
                       403, "origin_not_allowed").json()["detail"]
        assert "https://my-mac.tail1234.ts.net" in said, origin  # the address that works is always named
    # The sentence a person reads in the Tailscale case: the page is open at an https address
    # that PUBLIC_URL does not name yet. It says which line to change.
    said = refused(client.post(PASSKEY_OPTIONS, headers={"Origin": "https://other-mac.tail1234.ts.net"}),
                   403, "origin_not_allowed").json()["detail"]
    assert said == ("Passkeys are tied to one address. This page is open at https://other-mac.tail1234.ts.net and this "
                    "relay's PUBLIC_URL is https://my-mac.tail1234.ts.net. To use passkeys here, set "
                    "PUBLIC_URL=https://other-mac.tail1234.ts.net in .env on the Mac and restart the Python relay.")
    # An Origin that is not an origin is not repeated, and http anywhere but localhost is not offered as a fix.
    for origin in ("https://evil.example/<script>", "http://my-mac.local:8000"):
        said = refused(client.post(PASSKEY_OPTIONS, headers={"Origin": origin}), 403, "origin_not_allowed").json()["detail"]
        assert origin not in said and "set PUBLIC_URL=" not in said

    monkeypatch.setattr(config, "PUBLIC_URL", "http://my-mac.local:8000")  # the default: plain http on the Wi-Fi
    assert client.post(PASSKEY_OPTIONS, headers={"Origin": LOCAL}).json()["rp_id"] == "localhost"
    refused(client.post(PASSKEY_OPTIONS, headers={"Origin": "https://my-mac.tail1234.ts.net"}), 403, "origin_not_allowed")


@pytest.mark.parametrize("kind", ["P-256", "RSA 2048"])
def test_a_passkey_is_added_with_the_password_and_then_signs_in_alone(client, kind):
    user = signup(client)
    key = Authenticator(key=RSA_PASSKEY if kind == "RSA 2048" else None)
    options = register_challenge(client, user)
    assert options == {
        "challenge": options["challenge"], "rp": {"id": "localhost", "name": "AskRelay"},
        "user": {"id": b64url(uuid.UUID(user.id).bytes), "name": user.email, "display_name": "Ada Lovelace"},
        "pub_key_cred_params": [{"type": "public-key", "alg": -7}, {"type": "public-key", "alg": -257}],
        "exclude_credentials": [], "timeout_ms": 120_000}
    assert len(options["challenge"]) == 54 and signin.challenge_ok(options["challenge"], "register:" + uuid.UUID(user.id).hex)

    added = send_passkey(client, user, key.create(options, name="  Touch ID on the Mac "))
    assert added.status_code == 201 and added.headers["cache-control"] == "no-store", added.text
    account = added.json()
    listed, = account["passkeys"]
    assert listed == {"id": key.credential_id, "name": "Touch ID on the Mac", "created_at": listed["created_at"], "last_used_at": None}
    assert STAMP.fullmatch(listed["created_at"]) and account["methods"] == ["password", "passkey"]
    assert account == user.account | {"methods": account["methods"], "passkeys": [listed]} == me(client, user.token).json()
    row = passkey_row(client, key)
    assert (row["rp_id"], row["alg"], row["sign_count"], bytes(row["public_key"]), str(row["user_id"])) == (
        "localhost", key.alg, 1, key.key.public_key().public_bytes(*SPKI), user.id)
    assert register_challenge(client, user)["exclude_credentials"] == [key.credential_id]

    # Signing in: no email, no password, and the token is the account's ordinary one.
    back = signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    assert back.token == user.token and back.id == user.id
    used, = back.account["passkeys"]
    assert STAMP.fullmatch(used["last_used_at"]) and used | {"last_used_at": None} == listed
    assert passkey_row(client, key)["sign_count"] == 2
    # user_handle is optional: absent, or null. When it is there it is this user.
    signed_in(passkey_login(client, key.get(passkey_challenge(client), user_handle=DROP)), passkeys=1)
    signed_in(passkey_login(client, key.get(passkey_challenge(client), user_handle=None)), passkeys=1)
    assert passkey_row(client, key)["sign_count"] == 4
    assert f"INFO relay.accounts auth route=passkey_login status=200 user={user.id}" in LOG
    assert not any(key.credential_id in line for line in LOG)


def other_key(kind: str) -> bytes:
    key = {"P-384": lambda: ec.generate_private_key(ec.SECP384R1()), "Ed25519": ed25519.Ed25519PrivateKey.generate,
           "RSA 1024": lambda: SMALL_KEY, "RSA 2048": lambda: RSA_PASSKEY}[kind]()
    return key.public_key().public_bytes(*SPKI)


def test_a_registration_that_does_not_verify_adds_nothing_and_burns_nothing(client, monkeypatch):
    user, other = signup(client), signup(client)
    key = Authenticator()
    options = register_challenge(client, user)
    hex_id = uuid.UUID(user.id).hex
    with monkeypatch.context() as patch:
        patch.setattr(signin, "CHALLENGE_TTL_S", -1)
        expired = signin.new_challenge("register:" + hex_id)
    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.new_challenge("register:" + hex_id)
    spent = signin.new_challenge("register:" + hex_id)
    assert signin.spend_challenge(spent, "register:" + hex_id)
    good = key.data(UP | UV | AT, None, 1, key.id)
    cases = {
        "the type of a sign-in": {"type": "webauthn.get"},
        "no type": {"type": None},
        "a challenge nobody issued": {"challenge": b64url(uuid.uuid4().bytes * 2 + bytes(8))},
        "a sign-in challenge": {"challenge": signin.new_challenge("passkey")},
        "an Apple / Google nonce": {"challenge": signin.new_challenge("signin")},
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
        "authenticator data that is not base64url": {"authenticator_data": b"\xff" * 80, "_raw": ("authenticator_data", "+/+/" * 20)},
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
    refused(send_passkey(client, user, body), 401, "passkey_invalid")  # the same registration again: its challenge is spent
    refused(send_passkey(client, user, key.create(register_challenge(client, user))), 409, "passkey_exists")
    # A credential belongs to one account: the same one offered to another account is refused there too.
    refused(send_passkey(client, other, key.create(register_challenge(client, other))), 409, "passkey_exists")
    assert [p["id"] for p in me(client, user.token).json()["passkeys"]] == [key.credential_id]
    assert me(client, other.token).json()["passkeys"] == []
    key.user_handle = uuid.UUID(user.id).bytes
    assert signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1).id == user.id


def test_adding_a_passkey_needs_the_current_password_an_allowed_page_and_a_name(client, providers):
    user = signup(client)
    for path in (NEW_PASSKEY, MY_PASSKEYS, APP_CODE):
        denied = client.post(path, json={"current_password": user.password}, headers={"Origin": LOCAL})
        assert denied.status_code == 401 and denied.content == DENIED  # the token first, and its old 401
    assert client.delete(f"{MY_PASSKEYS}/abc").content == DENIED

    # The page: asked before the password, so a page at the wrong address costs no guess.
    for origin in (None, "http://127.0.0.1:8000", "https://evil.example"):
        refused(new_passkey_options(client, user, origin=origin, password="wrong-" + new_password()), 403, "origin_not_allowed")
    assert signin._attempts == {}
    options = register_challenge(client, user)
    key = Authenticator()
    for origin in (None, "http://127.0.0.1:8000", "https://evil.example"):
        refused(send_passkey(client, user, key.create(options), origin), 403, "origin_not_allowed")

    # The name
    for name in ("", "   ", "n" * 81, "two\nlines"):
        refused(send_passkey(client, user, key.create(options, name=name)), 422, "invalid_name")
    for alg in (None, "-7", -7.5, True, [-7], DROP):
        body = key.create(options) | {"public_key_alg": alg}
        refused(send_passkey(client, user, {name: value for name, value in body.items() if value is not DROP}), 422, "invalid_request")
    assert me(client, user.token).json()["passkeys"] == []

    # The password: the token alone adds no way to sign in. Five wrong ones lock this user.
    refused(client.post(NEW_PASSKEY, json={}, headers=user.headers | {"Origin": LOCAL}), 422, "invalid_request")
    for _ in range(5):
        refused(new_passkey_options(client, user, password=new_password()), 403, "wrong_password")
    locked = refused(new_passkey_options(client, user), 429, "too_many_attempts")  # even the right one, now
    assert 0 < int(locked.headers["retry-after"]) <= 900
    refused(change_password(client, user.token, user.password, new_password()), 429, "too_many_attempts")  # one count per user
    signin._attempts.clear()
    assert send_passkey(client, user, key.create(register_challenge(client, user), name="n" * 80)).status_code == 201
    assert signin._attempts == {}  # the right password cleared the count

    # An account without a password has nothing to prove itself with: 409, whatever is sent.
    nonce = fresh_nonce(client)
    google = signed_in(sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce,
                                    invite_code=invite(client)), created=True)
    google.password = "anything at all"
    refused(new_passkey_options(client, google), 409, "no_password")
    paired = SimpleNamespace(headers=auth_headers(client, "pair-" + uuid.uuid4().hex[:8]), password="anything at all")
    refused(new_passkey_options(client, paired), 409, "no_password")


def auth_headers(client, name: str) -> dict:
    """A user made the way app.pair makes one: a name and a token, no email, no password."""
    row = run(client, store.upsert_user, name)
    token = secret(config.make_token(row["id"], row["token_version"]))
    secret(token.split(".")[1])
    return bearer(token)


def test_ten_passkeys_and_not_one_more(client):
    user = signup(client)
    early = register_challenge(client, user)  # asked for while there was room
    keys = [with_passkey(client, user)[1] for _ in range(10)]
    account = me(client, user.token).json()
    assert [p["id"] for p in account["passkeys"]] == [key.credential_id for key in keys]  # oldest first
    refused(new_passkey_options(client, user), 409, "too_many_passkeys")
    eleventh = Authenticator()
    body = eleventh.create(early)
    refused(send_passkey(client, user, body), 409, "too_many_passkeys")
    # The statement that writes the row counts too (two additions at once must count each other).
    made = signin.new_passkey(uuid.UUID(user.id), body["id"], body["client_data_json"], body["authenticator_data"],
                              body["public_key"], body["public_key_alg"])
    insert = partial(store.insert_passkey, uuid.UUID(user.id), body["id"], made.rp_id, made.public_key, made.alg, 1, "x")
    assert run(client, insert, 10) == "too_many" and run(client, partial(store.insert_passkey, uuid.uuid4(), "x", "localhost", b"", -7, 0, "x"), 10) == "gone"
    assert len(me(client, user.token).json()["passkeys"]) == 10

    # Removing one makes room, and the challenge that was refused for "too many" was not spent.
    removed = client.delete(f"{MY_PASSKEYS}/{keys[0].credential_id}", headers=user.headers)
    assert removed.status_code == 200 and len(removed.json()["passkeys"]) == 9
    assert send_passkey(client, user, body).status_code == 201
    assert [p["id"] for p in me(client, user.token).json()["passkeys"]] == [key.credential_id for key in (*keys[1:], eleventh)]


def test_a_sign_in_that_does_not_verify_is_refused_and_burns_nothing(client, monkeypatch):
    monkeypatch.setattr(config, "PUBLIC_URL", "https://relay.example")
    user, key = with_passkey(client)
    other, other_passkey = with_passkey(client)
    stranger = Authenticator()
    options = passkey_challenge(client)
    with monkeypatch.context() as patch:
        patch.setattr(signin, "CHALLENGE_TTL_S", -1)
        expired = signin.new_challenge("passkey")
    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.new_challenge("passkey")
    spent = signin.new_challenge("passkey")
    assert signin.spend_challenge(spent, "passkey")

    def flipped(at: int):
        return lambda data: data[:at] + bytes([data[at] ^ 1]) + data[at + 1:]

    cases = {
        "the type of a registration": {"type": "webauthn.create"},
        "a challenge nobody issued": {"challenge": b64url(uuid.uuid4().bytes * 2 + bytes(8))},
        "an Apple / Google nonce": {"challenge": signin.new_challenge("signin")},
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
    assert signed_in(passkey_login(client, key.get(passkey_challenge(client), count=stored + 40)), passkeys=1).id == user.id
    assert passkey_row(client, key)["sign_count"] == stored + 40


def test_a_passkey_that_does_not_count_keeps_working(client):
    # Passkeys that sync through iCloud Keychain report a counter of zero, always.
    user, key = with_passkey(client, counts=False)
    for _ in range(3):
        body = key.get(passkey_challenge(client))
        assert signed_in(passkey_login(client, body), passkeys=1).id == user.id
        refused(passkey_login(client, body), 401, "passkey_invalid")  # still once per challenge
    assert passkey_row(client, key)["sign_count"] == 0
    # The rule as the database holds it, for two requests that bring the same assertion at once.
    used = partial(run, client, store.passkey_used, key.credential_id)
    assert [used(0), used(0), used(7), used(7), used(6), used(0), used(8)] == [True, True, True, False, False, False, True]
    assert run(client, store.passkey_used, "no such credential", 1) is False
    # Once it has counted, zero is going backwards.
    refused(passkey_login(client, key.get(passkey_challenge(client))), 401, "passkey_invalid")


def test_a_reset_removes_the_passkeys_the_old_password_let_in(client):
    """A passkey is added with the current password. Whoever knew the password that a reset
    replaces (someone who made the account under another person's address, or read the password
    on the way) must not keep a way in: the reset from the Mac ends every one of them."""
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
    """An id with a NUL in it passes every check before the lookup (anyone gets a challenge),
    and Postgres takes no such text: that must be the ordinary refusal, never a 500."""
    key = Authenticator()
    for odd in ("\u0000", "abc\u0000def", key.credential_id + "\u0000"):
        refused(passkey_login(client, key.get(passkey_challenge(client), id=odd, user_handle=DROP)), 401, "passkey_invalid")
    user, _ = with_passkey(client)
    refused(client.delete(f"{MY_PASSKEYS}/%00", headers=user.headers), 404, "not_found")
    refused(client.delete(f"{MY_PASSKEYS}/a%00b", headers=user.headers), 404, "not_found")
    assert len(me(client, user.token).json()["passkeys"]) == 1


def test_a_passkey_of_a_disabled_account_is_told_so_only_after_it_verified(client):
    user, key = with_passkey(client)
    assert run(client, store.set_disabled, user.email, "", True)["id"] == uuid.UUID(user.id)
    options = passkey_challenge(client)
    refused(passkey_login(client, key.get(options, signer=Authenticator())), 401, "passkey_invalid")  # nothing, without the key
    refused(passkey_login(client, key.get(options)), 403, "account_disabled")
    assert f"INFO relay.accounts auth route=passkey_login status=403 user={user.id} code=account_disabled" in LOG
    run(client, store.set_disabled, user.email, "", False)
    back = signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    assert back.token != user.token and me(client, back.token).status_code == 200 and me(client, user.token).status_code == 401


def test_removing_a_passkey_needs_only_the_token_and_only_removes_ones_own(client):
    user, key = with_passkey(client)
    other, other_passkey = with_passkey(client)
    for unknown in (other_passkey.credential_id, b64url(uuid.uuid4().bytes), "x"):
        gone = refused(client.delete(f"{MY_PASSKEYS}/{unknown}", headers=user.headers), 404, "not_found")
        assert gone.headers["cache-control"] == "no-store"
    assert len(me(client, other.token).json()["passkeys"]) == 1 == len(me(client, user.token).json()["passkeys"])

    removed = client.delete(f"{MY_PASSKEYS}/{key.credential_id}", headers=user.headers)
    assert removed.status_code == 200 and removed.json() == user.account == me(client, user.token).json()  # methods: password only
    refused(client.delete(f"{MY_PASSKEYS}/{key.credential_id}", headers=user.headers), 404, "not_found")
    refused(passkey_login(client, key.get(passkey_challenge(client))), 401, "passkey_invalid")
    assert signed_in(passkey_login(client, other_passkey.get(passkey_challenge(client))), passkeys=1).id == other.id
    # A deleted account takes its passkeys with it.
    assert delete_account(client, other.token, other.password).status_code == 204
    assert passkey_row(client, other_passkey) is None
    refused(passkey_login(client, other_passkey.get(passkey_challenge(client))), 401, "passkey_invalid")


# ------------------------------------------------------------------------------- app codes

RFC7636_VERIFIER, RFC7636_CHALLENGE = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"


def app_code(client, headers: dict, challenge=DROP) -> dict:
    made = client.post(APP_CODE, headers=headers, json=None if challenge is DROP else {"challenge": challenge})
    assert made.status_code == 201 and made.headers["cache-control"] == "no-store", made.text
    secret(made.json()["code"])
    return made.json()


def exchange(client, code: str, verifier=DROP):
    return client.post(EXCHANGE, json={"code": code} | ({} if verifier is DROP else {"verifier": verifier}))


def app_code_row(client, code: str) -> dict | None:
    return one(client, "select *, extract(epoch from expires_at - created_at) as ttl from auth_codes where code_hash = %s",
               (hashlib.sha256(code.encode()).hexdigest(),))


def test_pkce_vector_shared_with_the_swift_tests():
    # RFC 7636, appendix B: the same pair is in the app's tests.
    assert b64url(hashlib.sha256(RFC7636_VERIFIER.encode()).digest()) == RFC7636_CHALLENGE
    assert signin.pkce_ok(RFC7636_VERIFIER, RFC7636_CHALLENGE) is True
    for verifier in (None, "", RFC7636_VERIFIER + "x", RFC7636_VERIFIER[:-1], RFC7636_CHALLENGE, RFC7636_VERIFIER.lower()):
        assert signin.pkce_ok(verifier, RFC7636_CHALLENGE) is False, verifier
    assert signin.pkce_ok(None, None) and signin.pkce_ok("anything", None)  # a code made without a challenge asks for none
    assert signin.pkce_challenge_ok(RFC7636_CHALLENGE)
    for challenge in ("", RFC7636_CHALLENGE[:-1], RFC7636_CHALLENGE + "A", RFC7636_CHALLENGE[:-1] + "N",  # N: spare bits set
                      RFC7636_CHALLENGE.replace("-", "+"), RFC7636_CHALLENGE + "=", "é" * 43, " " + RFC7636_CHALLENGE[1:]):
        assert not signin.pkce_challenge_ok(challenge), challenge
    assert len(signin.new_app_code()) == 43 and signin.new_app_code() != signin.new_app_code()


def test_the_qr_code_carries_one_sign_in_to_the_phone(client, monkeypatch):
    monkeypatch.setattr(config, "PUBLIC_URL", "http://My-Mac.local:8000/")
    user = signup(client)
    made = app_code(client, user.headers)
    assert set(made) == {"code", "expires_in", "link", "qr_svg"} and made["expires_in"] == 120
    code = made["code"]
    assert re.fullmatch(r"[A-Za-z0-9_-]{43}", code)
    # The link the Camera app opens: built like app.pair's, from PUBLIC_URL, never from the request.
    assert made["link"] == f"askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&code={code}"
    assert parse_qs(urlsplit(made["link"]).query) == {"url": ["http://my-mac.local:8000"], "code": [code]}
    assert made["qr_svg"] == qrcode.make(made["link"], image_factory=qrcode.image.svg.SvgPathImage, border=2).to_string().decode()
    assert made["qr_svg"].startswith("<svg ") and 'viewBox="0 0 ' in made["qr_svg"] and "<script" not in made["qr_svg"]
    row = app_code_row(client, code)  # stored hashed: the code itself is nowhere in the row
    assert (row["kind"], str(row["user_id"]), row["challenge"], row["email"], row["used_at"], float(row["ttl"])) == (
        "app", user.id, None, None, None, 120.0)
    assert code not in str(row)

    phone = signed_in(exchange(client, code))
    assert phone.token == user.token and phone.account == user.account  # the same account, its ordinary token
    assert app_code_row(client, code)["used_at"] is not None
    refused(exchange(client, code), 403, "code_invalid")  # once
    for junk in ("", "x", code[:-1], code.lower(), code + " ", signin.new_app_code()):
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
    assert joined.status_code == 200 and bearer(joined.json()["token"]) == paired and joined.json()["account"]["methods"] == []


def test_a_code_for_the_apps_sign_in_sheet_needs_its_verifier(client):
    user = signup(client)

    def sheet_code() -> str:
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

    for challenge in ("", "x", RFC7636_CHALLENGE[:-1], RFC7636_CHALLENGE + "A", RFC7636_CHALLENGE[:-1] + "N",
                      RFC7636_CHALLENGE.replace("-", "+"), "plain-" + "a" * 37):
        refused(client.post(APP_CODE, headers=user.headers, json={"challenge": challenge}), 422, "invalid_request")
    for challenge in (5, True, [RFC7636_CHALLENGE], {"S256": RFC7636_CHALLENGE}):
        refused(client.post(APP_CODE, headers=user.headers, json={"challenge": challenge}), 422, "invalid_request")
    assert one(client, "select count(*) as n from auth_codes where user_id = %s and used_at is null", (user.id,))["n"] == 0


def test_an_app_code_dies_with_time_with_the_account_and_with_every_sign_out(client):
    user = signup(client)
    # Time: 120 s for the QR code, 60 s for the sheet.
    for challenge, verifier in ((DROP, DROP), (RFC7636_CHALLENGE, RFC7636_VERIFIER)):
        code = app_code(client, user.headers, challenge)["code"]
        assert one(client, "update auth_codes set expires_at = now() - interval '1 second' where code_hash = %s returning kind",
                   (hashlib.sha256(code.encode()).hexdigest(),))
        refused(exchange(client, code, verifier), 403, "code_invalid")
        assert app_code_row(client, code)["used_at"] is None  # refused for its age, not consumed

    # A disabled account: told so only to whoever holds a good code, and the code is used up.
    code = app_code(client, user.headers)["code"]
    run(client, store.set_disabled, user.email, "", True)
    refused(exchange(client, signin.new_app_code()), 403, "code_invalid")
    refused(exchange(client, code), 403, "account_disabled")
    run(client, store.set_disabled, user.email, "", False)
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
    user = signup(client)
    code, real, arrived, both_here = app_code(client, user.headers)["code"], store.consume_code, [], asyncio.Event()

    async def together(*args):
        # Both requests are at the statement before either runs it, and they start it in the same
        # turn of the event loop: a consume made of a select and then an update lets both through
        # (seen with the code broken that way; a wait that polls let the first one finish alone).
        arrived.append(args)
        if len(arrived) == 2:
            both_here.set()
        await both_here.wait()
        return await real(*args)

    monkeypatch.setattr(store, "consume_code", together)
    with ThreadPoolExecutor(2) as threads:
        both = sorted((threads.submit(exchange, client, code) for _ in range(2)), key=lambda reply: reply.result().status_code)
    signed_in(both[0].result())
    refused(both[1].result(), 403, "code_invalid")


PASSKEY_BODIES = {  # route -> (text fields, whole-number fields, optional text fields)
    PASSKEY_LOGIN: (("id", "client_data_json", "authenticator_data", "signature"), (), ("user_handle",)),
    EXCHANGE: (("code",), (), ("verifier",)),
    NEW_PASSKEY: (("current_password",), (), ()),
    MY_PASSKEYS: (("name", "id", "client_data_json", "authenticator_data", "public_key"), ("public_key_alg",), ()),
    APP_CODE: ((), (), ("challenge",)),
}


@pytest.mark.parametrize("path", list(PASSKEY_BODIES))
def test_the_passkey_and_code_routes_refuse_a_body_they_cannot_read(client, path):
    user = signup(client)
    texts, numbers, optional = PASSKEY_BODIES[path]
    good = dict.fromkeys(texts, "x") | dict.fromkeys(numbers, -7)

    def send(content, headers=JSON):
        return client.post(path, content=content, headers={**user.headers, "Origin": LOCAL, **headers})

    def not_about_the_body(response):
        assert response.status_code not in (413, 415) and response.json().get("code") != "invalid_request", response.text

    refused(send(b" " * (16 * 1024 + 1)), 413, "too_large")
    refused(send(iter([b" " * 9000, b" " * 9000])), 413, "too_large")
    for kind in ({}, {"Content-Type": "text/plain"}):
        refused(send(json.dumps(good).encode(), kind), 415, "unsupported_media_type")
    for content in (b"not JSON", b"[]", b"null", b"{", json.dumps([good]).encode()):
        refused(send(content), 422, "invalid_request")
    for name in texts:
        refused(send(json.dumps({key: value for key, value in good.items() if key != name}).encode()), 422, "invalid_request")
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


# ---------------------------------------------------------------------------------- the log


def test_the_access_log_drops_the_query_however_uvicorn_sets_up_its_logging():
    """uvicorn's access line carries the request target, and the query of GET /v1/search is the
    words someone typed. The filter is on the logger: it holds when uvicorn configured logging
    before it imported the app (the command line) and when it does so afterwards (uvicorn.run(app))."""
    import logging.config

    import uvicorn.config

    logger, seen = logging.getLogger("uvicorn.access"), []

    class Seen(logging.Handler):
        def emit(self, record: logging.LogRecord) -> None:
            seen.append(record.getMessage())

    def access(target: str) -> None:  # the call uvicorn makes for every request (h11_impl, httptools_impl)
        logger.info('%s - "%s %s HTTP/%s" %d', "127.0.0.1:50000", "GET", target, "1.1", 200)

    before = logger.handlers[:], logger.propagate, logger.level
    try:
        for configure in (lambda: None, lambda: logging.config.dictConfig(uvicorn.config.LOGGING_CONFIG)):
            configure()
            handler = Seen()
            logger.addHandler(handler)
            logger.setLevel(logging.INFO)
            access("/v1/search?q=la+capitale+de+l%27Australie&k=5")
            access("/v1/sessions")
            logger.removeHandler(handler)
    finally:
        logger.handlers[:], logger.propagate = before[0], before[1]
        logger.setLevel(before[2])
    assert seen == ['127.0.0.1:50000 - "GET /v1/search HTTP/1.1" 200', '127.0.0.1:50000 - "GET /v1/sessions HTTP/1.1" 200'] * 2


def test_the_page_is_never_shown_in_a_frame(client):
    """Inside another site's frame a click can be steered (sign out everywhere, remove a passkey)."""
    page = client.get("/")
    assert page.status_code == 200 and page.headers["content-type"].startswith("text/html")
    assert page.headers["x-frame-options"] == "DENY"
    assert page.headers["content-security-policy"] == "frame-ancestors 'none'"


def test_the_log_of_the_whole_run_holds_none_of_the_secrets(client, providers):
    # A run of its own, so this test means something alone too: every kind of secret goes through once.
    user = signup(client)
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(reset(client, user.email, stored_code(client, "reset", email=new_email()), new_password()), 403, "code_invalid")
    nonce = fresh_nonce(client)
    refused(sign_in_with(client, "apple", id_token(make_claims("apple", nonce), key=OTHER_KEY), nonce), 401, "invalid_token")
    google = signed_in(sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce,
                                    invite_code=invite(client)), created=True)
    signed_in(client.post(ROTATE, headers=google.headers))
    _, key = with_passkey(client, user)
    secret(key.credential_id)
    signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    signed_in(exchange(client, app_code(client, user.headers)["code"]), passkeys=1)
    signed_in(exchange(client, app_code(client, user.headers, RFC7636_CHALLENGE)["code"], secret(RFC7636_VERIFIER)), passkeys=1)
    assert delete_account(client, user.token, user.password).status_code == 204

    text = "\n".join(LOG)
    lines = [line for line in LOG if line.startswith("INFO relay.accounts auth route=")]
    assert len(lines) >= 8 and len(SECRETS) >= 20
    assert f"INFO relay.accounts auth route=email_signup status=201 user={user.id}" in LOG  # ids and statuses are there
    assert "INFO relay.accounts auth route=email_login status=401 user=- code=invalid_credentials" in LOG
    assert f"INFO relay.accounts auth route=delete status=204 user={user.id}" in LOG
    kinds = {"email": user.email, "password": user.password, "nonce": nonce, "token": user.token,
             "signature": user.token.split(".")[1]}
    assert all(value in SECRETS for value in kinds.values())
    assert any(CODE.fullmatch(value) for value in SECRETS) and any(value.startswith("eyJ") for value in SECRETS)
    leaked = sorted(value for value in SECRETS if value and value in text)
    assert leaked == [], f"{len(leaked)} secret(s) in the log"
    assert "@example.org" not in text  # no email at all, known to this file or not

    # The check itself: a secret that is logged is found.
    canary = secret("canary-" + uuid.uuid4().hex)
    logging.getLogger("relay.accounts").info("auth route=canary user=%s", canary)
    assert [value for value in SECRETS if value in "\n".join(LOG)] == [canary]
    SECRETS.discard(canary)
    LOG.pop()
