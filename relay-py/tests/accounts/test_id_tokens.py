"""The ID tokens of Apple and Google: what must fail, the nonce, and the key sets they are checked with."""

import asyncio
import base64
import hashlib
import hmac
import json
import time
from concurrent.futures import ThreadPoolExecutor

import pytest
from cryptography.hazmat.primitives import serialization

from app import config, signin

from .helpers import DROP, LOG, b64url, invite, one, refused, secret, signed_in
from .identity_providers import (
    AUDIENCE,
    KEY,
    OTHER_KEY,
    SMALL_KEY,
    fresh_nonce,
    id_token,
    jwk,
    make_claims,
    sign_in_with,
)

# ---------------------------------------------------------------------------- tokens that must fail


def _flipped(token: str) -> str:
    """Change one bit of a token's signature.

    Args:
        token (str): A good token.

    Returns:
        str: The same token but for that bit.
    """
    head, body, signature = token.split(".")
    raw = bytearray(base64.urlsafe_b64decode(signature + "=="))
    raw[10] ^= 1
    return secret(f"{head}.{body}.{b64url(bytes(raw))}")


def _other_claims(token: str, claims: dict) -> str:
    """Put the signature of one token on the claims of another.

    Args:
        token (str): A good token.
        claims (dict): What it is made to say.

    Returns:
        str: The token nobody signed.
    """
    head, _, signature = token.split(".")
    return secret(f"{head}.{secret(b64url(json.dumps(claims).encode()))}.{signature}")


def _hs256_keyed_with_the_public_key(claims: dict) -> str:
    """Sign with the provider's public key used as an HMAC secret.

    The classic confusion: a verifier that takes the algorithm from the token checks an HMAC with
    the "key" it has, the public one, which everybody knows.

    Args:
        claims (dict): What the token says.

    Yields:
        str: The token keyed with the PEM form of the key, then with the DER form.
    """
    signed = (
        f"{b64url(json.dumps({'alg': 'HS256', 'kid': 'k1'}).encode())}.{secret(b64url(json.dumps(claims).encode()))}"
    )
    for encoding, form in (
        (serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo),
        (serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo),
    ):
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
    "its own key set in the header": (
        {},
        lambda c: id_token(c, key=OTHER_KEY, header={"jku": "https://evil.example.org/keys"}),
    ),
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
    """One thing wrong is enough: no account is made, and the nonce stays good for an honest try.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        provider (str): `apple` or `google`.
        case (str): What is wrong, a key of BAD_TOKENS.
    """
    changes, make = BAD_TOKENS[case]
    for name, value in changes.items():
        if value == "list":  # the right value, wrapped in a list
            changes = changes | {name: [make_claims(provider, "x")[name]]}
    nonce = fresh_nonce(client)
    claims = make_claims(provider, nonce, **changes)
    refused(sign_in_with(client, provider, make(claims), nonce, invite_code=invite(client)), 401, "invalid_token")
    assert signin.challenges.challenge_ok(nonce, "signin")  # a token that fails does not burn the nonce
    assert one(client, "select 1 as found from identities where subject = %s", (str(claims.get("sub")),)) is None
    # and the very same claims, properly signed, pass: the refusal above was about that one thing
    if not changes:
        signed_in(sign_in_with(client, provider, id_token(claims), nonce, invite_code=invite(client)), created=True)


@pytest.mark.parametrize("provider", ["apple", "google"])
def test_exp_has_a_minute_of_leeway(client, providers, provider):
    """The clocks of two machines differ: a token 30 seconds past its end still signs in.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        provider (str): `apple` or `google`.
    """
    nonce = fresh_nonce(client)
    late = id_token(make_claims(provider, nonce, exp=int(time.time()) - 30))
    signed_in(sign_in_with(client, provider, late, nonce, invite_code=invite(client)), created=True)


def test_a_token_from_the_other_provider_is_refused(client, providers):
    """Both stand-ins publish the same key, so only `iss` and `aud` tell the two apart.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    for sent_to, made_for in (("google", "apple"), ("apple", "google")):
        nonce = fresh_nonce(client)
        token = id_token(make_claims(made_for, nonce))
        refused(sign_in_with(client, sent_to, token, nonce, invite_code=invite(client)), 401, "invalid_token")
        mixed = id_token(make_claims(made_for, nonce, aud=AUDIENCE[sent_to]))  # right audience, wrong issuer
        refused(sign_in_with(client, sent_to, mixed, nonce, invite_code=invite(client)), 401, "invalid_token")
        assert signin.challenges.challenge_ok(nonce, "signin")


@pytest.mark.parametrize("provider", ["apple", "google"])
def test_the_nonce_is_this_relays_single_use_and_bound_to_the_token(client, providers, provider):
    """Only a live nonce of this relay whose hash is in the token will do. A mismatch does not spend it.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        provider (str): `apple` or `google`.
    """

    def attempt(challenge, **changes):
        """Sign in with a token asked for with this challenge, and send the challenge along.

        Args:
            challenge (str): The nonce, good or bad.
            **changes (object): Claims to replace.

        Returns:
            httpx.Response: The reply. With everything right it is `invite_required`: no invite is sent.
        """
        return sign_in_with(client, provider, id_token(make_claims(provider, challenge, **changes)), challenge)

    # replayed: the first token verifies (403: no invite, so no account), which spends the nonce
    nonce = fresh_nonce(client)
    refused(attempt(nonce), 403, "invite_required")
    refused(attempt(nonce), 401, "nonce_invalid")
    assert not signin.challenges.challenge_ok(nonce, "signin")

    # unknown: never issued by this relay
    made_up = secret(b64url(bytes(range(40))))
    refused(attempt(made_up), 401, "nonce_invalid")
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = secret(signin.challenges.new_challenge("signin"))
    refused(attempt(foreign), 401, "nonce_invalid")

    # mismatched: the token was asked for with another nonce than the one sent along
    one_nonce, another = fresh_nonce(client), fresh_nonce(client)
    token = id_token(make_claims(provider, one_nonce))
    refused(sign_in_with(client, provider, token, another), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=one_nonce), 401, "nonce_invalid")  # the nonce itself where its hash belongs
    refused(attempt(one_nonce, nonce=DROP), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=12345), 401, "nonce_invalid")
    refused(attempt(one_nonce, nonce=signin.challenges.nonce_hash(one_nonce).upper()), 401, "nonce_invalid")
    # nothing was spent
    assert signin.challenges.challenge_ok(one_nonce, "signin") and signin.challenges.challenge_ok(another, "signin")

    # expired, and a challenge made for something else
    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(signin.challenges, "CHALLENGE_TTL_S", -1)
        expired = fresh_nonce(client)
    refused(attempt(expired), 401, "nonce_invalid")
    refused(attempt(secret(signin.challenges.new_challenge("passkey"))), 401, "nonce_invalid")


def test_a_provider_that_is_not_configured_is_a_404(client, providers, monkeypatch):
    """Without its id in the settings a provider is not offered, and an empty audience lets no token in.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        monkeypatch (pytest.MonkeyPatch): Empties APPLE_BUNDLE_ID, then GOOGLE_CLIENT_ID.
    """
    monkeypatch.setattr(config, "APPLE_BUNDLE_ID", "")
    assert client.get("/v1/auth/config").json() == {
        "providers": ["email", "passkey", "google"],
        "google_client_id": AUDIENCE["google"],
        "signup": "invite",
    }
    nonce = fresh_nonce(client)
    token = id_token(make_claims("apple", nonce, aud=""))
    refused(sign_in_with(client, "apple", token, nonce), 404, "provider_disabled")
    with pytest.raises(signin.id_tokens.TokenRefused):  # even asked directly: an empty audience matches nothing
        asyncio.run(signin.id_tokens.verify_id_token("apple", token, nonce))
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", "")
    refused(sign_in_with(client, "google", "x.y.z", nonce), 404, "provider_disabled")
    assert client.get("/v1/auth/config").json() == {
        "providers": ["email", "passkey"],
        "google_client_id": None,
        "signup": "invite",
    }


# -------------------------------------------------------------------------- the providers' key sets


def rewind(provider: str, seconds: float, *, only_the_try: bool = False) -> None:
    """Make the relay's copy of a key set older.

    Args:
        provider (str): `apple` or `google`.
        seconds (float): By how much.
        only_the_try (bool): Age the last try, not the keys themselves.
    """
    keys = signin.id_tokens._key_sets[provider]
    keys.tried_at -= seconds
    if not only_the_try:
        keys.fetched_at -= seconds


def test_a_key_set_is_fetched_once_and_refetched_only_within_limits(client, providers):
    """Keys come from memory for 6 hours, and an unknown kid is worth one fetch in 5 minutes at most.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """

    def attempt(key=KEY, kid="k1"):
        """Sign in with Apple, without an invite.

        Args:
            key (rsa.RSAPrivateKey): The key that signs the token.
            kid (str): The key the token names.

        Returns:
            httpx.Response: The reply: `invite_required` when the token verified.
        """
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
    """A provider that is down gets one try per 15 seconds, and its last keys are trusted for a day.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """

    def attempt():
        """Sign in with Google, without an invite.

        Returns:
            tuple[httpx.Response, str]: The reply, `invite_required` when the token verified, and its nonce.
        """
        nonce = fresh_nonce(client)
        response = sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce)
        return response, nonce

    providers.down = True
    response, nonce = attempt()
    refused(response, 503, "provider_unavailable")
    assert signin.challenges.challenge_ok(nonce, "signin")  # nothing was verified: the nonce is still good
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


@pytest.mark.parametrize(
    "what", ["nothing listens", "not JSON", "no keys", "over 64 KiB", "only a small key", "junk entries"]
)
def test_a_key_set_that_cannot_be_used_is_a_503(client, providers, monkeypatch, what):
    """The log says the fetch failed, the nonce stays good, and one usable key among junk is enough.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        monkeypatch (pytest.MonkeyPatch): Points Apple's address at a port where nothing listens, then back.
        what (str): What is wrong with the key set.
    """
    if what == "nothing listens":
        monkeypatch.setattr(config, "APPLE_JWKS_URL", "http://127.0.0.1:9/keys")
    providers.body = {
        "not JSON": b"<html>sorry</html>",
        "no keys": b'{"keys": []}',
        "over 64 KiB": json.dumps({"keys": [jwk(KEY, "k1")], "padding": "x" * 70_000}).encode(),
        "only a small key": json.dumps({"keys": [jwk(SMALL_KEY, "k1")]}).encode(),
        "junk entries": json.dumps(
            {
                "keys": [
                    "k1",
                    7,
                    None,
                    {"kty": "RSA", "kid": "k1"},
                    {"kty": "EC", "kid": "k1"},
                    jwk(KEY, "k1") | {"n": "****"},
                    jwk(KEY, "k1") | {"use": "enc"},
                    jwk(KEY, "k1") | {"kid": 1},
                ]
            }
        ).encode(),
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
    """Four sign-ins that find no keys wait for one fetch and all verify with it.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        monkeypatch (pytest.MonkeyPatch): Makes the fetch slow.
    """
    real, started = signin.id_tokens._fetch_keys, []

    def slow(url):
        """Note the fetch, then do it late enough for the other sign-ins to arrive.

        Args:
            url (str): Where the keys are.

        Returns:
            dict[str, rsa.RSAPublicKey]: The keys by `kid`, as `_fetch_keys` gives them.
        """
        started.append(url)
        time.sleep(0.3)
        return real(url)

    monkeypatch.setattr(signin.id_tokens, "_fetch_keys", slow)

    def attempt(_):
        """Sign in with Google, without an invite.

        Args:
            _ (int): Its number, which nothing needs.

        Returns:
            int: The status: 403 when the token verified.
        """
        nonce = fresh_nonce(client)
        return sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce).status_code

    with ThreadPoolExecutor(4) as threads:
        assert list(threads.map(attempt, range(4))) == [403] * 4  # all verified
    assert len(started) == 1 and providers.hits["google"] == 1
