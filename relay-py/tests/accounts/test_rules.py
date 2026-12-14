"""The rules of signing in, without a request: names, passwords, codes, challenges, the count of guesses, settings."""

import ast
import hashlib
import re
import time
import uuid

import pytest

from app import config, signin
from harness import RELAY_DIR

from .helpers import CODE
from .identity_providers import AUDIENCE


def test_nonce_hash_vector_shared_with_the_swift_tests():
    """The app hands this hash to Apple or Google. The same vector is in the Swift tests."""
    assert (
        signin.challenges.nonce_hash("askrelay-test-nonce")
        == "1262ac261efcc698e471521f27927d2976a0d2ebb7abf695381635d5882f39cf"
    )


def test_email_name_and_password_rules():
    """What is refused, what is tidied up, and the limits from both sides."""
    assert signin.validation.clean_email("  Ada@Example.ORG \n") == "ada@example.org"
    assert signin.validation.clean_email("a" * 249 + "@b.co") is not None  # 254 characters
    for bad in (
        "",
        "ada",
        "@example.org",
        "ada@",
        "ada@example",
        "a@b@c.org",
        "ada @example.org",
        "ada@exa mple.org",
        "ada\t@example.org",
        "ada@example.org\x00",
        "ada\u00a0@example.org",
        "ada\u200b@example.org",
        "a" * 250 + "@b.co",
    ):
        assert signin.validation.clean_email(bad) is None, repr(bad)

    assert (
        signin.validation.clean_name("  Ada Lovelace ") == "Ada Lovelace"
        and signin.validation.clean_name("Zoë 李") == "Zoë 李"
    )
    assert signin.validation.clean_name("x" * 80) == "x" * 80
    for bad in ("", "   ", "x" * 81, "a\nb", "evil\x1b[31m", "a\u200bb", "a\x00"):
        assert signin.validation.clean_name(bad) is None, repr(bad)

    assert signin.validation.new_password("12345678", None) == "12345678" and signin.validation.new_password(
        "x" * 128, None
    )
    assert (
        signin.validation.new_password("1234567", None) is None
        and signin.validation.new_password("x" * 129, None) is None
    )
    assert signin.validation.new_password("ada@example.org", "ada@example.org") is None
    # the email, however it is cased
    assert signin.validation.new_password("Ada@Example.ORG", "ada@example.org") is None
    assert (
        signin.validation.new_password("ｐａｓｓｗｏｒｄ１", None) == "password1"
        and signin.validation.nfkc("ﬁancée") == "fiancée"
    )  # NFKC


def test_a_password_hash_carries_its_cost_and_is_checked_at_that_cost(monkeypatch):
    """Changing the cost locks nobody out: an old hash still checks, and only a cheaper one is due for renewal.

    Args:
        monkeypatch (pytest.MonkeyPatch): Moves the cost up and down.
    """
    monkeypatch.setattr(signin.passwords, "SCRYPT_LOG_N", 15)  # the real cost, once
    started = time.perf_counter()
    stored = signin.passwords._hash_password("correct horse")
    cost = time.perf_counter() - started
    # 16-byte salt, 32-byte key
    assert re.fullmatch(r"scrypt\$15\$8\$3\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=", stored)
    assert 0.02 < cost < 10  # real work (about 0.2 s here), and maxmem lets n = 2^15 run at all
    assert signin.passwords._check_password("correct horse", stored) and not signin.passwords._check_password(
        "correct horsf", stored
    )
    assert signin.passwords._hash_password("correct horse") != stored  # a salt of its own
    assert not signin.passwords.needs_rehash(stored)
    monkeypatch.setattr(signin.passwords, "SCRYPT_LOG_N", 16)
    assert signin.passwords.needs_rehash(stored)
    monkeypatch.setattr(signin.passwords, "SCRYPT_LOG_N", 4)
    assert signin.passwords._check_password("correct horse", stored)  # at ITS cost, read back from the string
    assert not signin.passwords.needs_rehash(stored)  # above today's cost: left alone
    for junk in (None, "", "not a hash", "bcrypt$15$8$3$AAAA$AAAA", "scrypt$x$8$3$AAAA$AAAA"):
        assert not signin.passwords._check_password("correct horse", junk)
    assert signin.passwords.needs_rehash("not a hash")


def test_codes_are_crockford_and_typing_is_forgiven():
    """A code has no I, L, O or U, and the look-alikes someone types are read as 1 and 0."""
    codes = {signin.codes.new_code() for _ in range(300)}
    assert len(codes) == 300 and all(CODE.fullmatch(code) for code in codes)
    assert signin.codes.normalize_code(" o1il-abcde \n") == "0111ABCDE"
    assert signin.codes.normalize_code("abcde 12345") == signin.codes.normalize_code("ABCDE-12345") == "ABCDE12345"
    assert signin.codes.hash_code("ABCDE12345") == hashlib.sha256(b"ABCDE12345").hexdigest()


def test_challenges_are_stateless_bound_to_a_purpose_and_spent_once(monkeypatch):
    """The MAC proves who issued a challenge, for what and until when. Only the spent ones are remembered.

    Args:
        monkeypatch (pytest.MonkeyPatch): Makes a challenge of another relay, and one that has expired.
    """
    challenge = signin.challenges.new_challenge("signin")
    assert re.fullmatch(r"[A-Za-z0-9_-]{54}", challenge) and signin.challenges.new_challenge("signin") != challenge
    # looking spends nothing
    assert signin.challenges.challenge_ok(challenge, "signin") and signin.challenges.challenge_ok(challenge, "signin")
    for purpose in ("passkey", "register:" + uuid.uuid4().hex, "signin:", ""):
        assert not signin.challenges.challenge_ok(challenge, purpose) and not signin.challenges.spend_challenge(
            challenge, purpose
        )
    for at in (0, 21, 30, 53):  # the random part, the expiry, the MAC, the last character's spare bits
        changed = challenge[:at] + ("A" if challenge[at] != "A" else "B") + challenge[at + 1 :]
        assert not signin.challenges.challenge_ok(changed, "signin"), at
    for junk in ("", "x", "A" * 54, challenge + "A", challenge[:-1], "é" * 54, "*" + challenge[1:], challenge + "\n"):
        assert not signin.challenges.challenge_ok(junk, "signin"), junk

    with monkeypatch.context() as patch:
        patch.setattr(config, "RELAY_SECRET", "another-relay-" + "y" * 32)
        foreign = signin.challenges.new_challenge("signin")
    with monkeypatch.context() as patch:
        patch.setattr(signin.challenges, "CHALLENGE_TTL_S", -1)
        expired = signin.challenges.new_challenge("signin")
    assert not signin.challenges.challenge_ok(foreign, "signin") and not signin.challenges.spend_challenge(
        foreign, "signin"
    )
    assert not signin.challenges.challenge_ok(expired, "signin") and not signin.challenges.spend_challenge(
        expired, "signin"
    )

    assert signin.challenges.spend_challenge(challenge, "signin") is True
    assert signin.challenges.spend_challenge(challenge, "signin") is False and not signin.challenges.challenge_ok(
        challenge, "signin"
    )
    signin.challenges._spent[b"long gone" * 3] = int(time.time()) - 1
    assert signin.challenges.spend_challenge(signin.challenges.new_challenge("passkey"), "passkey")
    assert len(signin.challenges._spent) == 2  # what has expired is forgotten: the set does not grow for ever


def test_the_throttle_counts_per_key_slides_and_is_capped(monkeypatch):
    """Five tries in any 15 minutes. A refused one adds no wait, and the table of keys cannot grow without end.

    Args:
        monkeypatch (pytest.MonkeyPatch): Shrinks the table to three keys.
    """
    key = "someone@example.org"
    assert [signin.throttle.throttled(key) for _ in range(5)] == [0] * 5
    wait = signin.throttle.throttled(key)
    assert 895 <= wait <= 900
    # a refused try is not counted: the wait does not grow
    assert signin.throttle.throttled(key) <= wait and len(signin.throttle._attempts[key]) == 5
    assert signin.throttle.throttled("someone-else@example.org") == 0
    signin.throttle.unthrottle(key)
    assert signin.throttle.throttled(key) == 0

    now = time.monotonic()
    signin.throttle._attempts[key] = [now - 899.5, now, now, now, now]
    assert signin.throttle.throttled(key) == 1  # half a second left: never 0 while it is refused
    signin.throttle._attempts[key][0] -= 1  # the oldest try is now 15 minutes old
    assert signin.throttle.throttled(key) == 0 and signin.throttle.throttled(key) > 0

    monkeypatch.setattr(signin.throttle, "THROTTLE_KEYS", 3)
    signin.throttle._attempts.clear()
    for name in "abcd":
        signin.throttle.throttled(name)
    assert list(signin.throttle._attempts) == ["b", "c", "d"]  # full: the oldest key went
    signin.throttle._attempts["c"] = [time.monotonic() - 1000]
    signin.throttle.throttled("e")
    assert list(signin.throttle._attempts) == ["b", "d", "e"]  # full again: what had expired went first


def test_config_refuses_settings_that_cannot_be_right(monkeypatch):
    """The relay does not start with a malformed Google client id, or keys fetched from elsewhere over plain http.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets one wrong value after the other.
    """
    config.check()
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", AUDIENCE["google"])
    config.check()
    for bad in (
        "my-client-id",
        "123-ABC.apps.googleusercontent.com",
        "x123-abc.apps.googleusercontent.com",
        "123-abc.apps.googleusercontent.com.evil.org",
        "123-abc.apps.googleusercontent.com\n",
        "123-abc_apps.googleusercontent.com",
        "-abc.apps.googleusercontent.com",
    ):
        monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", bad)
        with pytest.raises(SystemExit, match="GOOGLE_CLIENT_ID"):
            config.check()
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", "")
    monkeypatch.setattr(config, "APPLE_JWKS_URL", "http://keys.example.org/auth/keys")  # keys over plain http
    with pytest.raises(SystemExit, match="APPLE_JWKS_URL"):
        config.check()


def test_the_account_code_never_reads_the_caller_address():
    """The caller's address and the Host say nothing here, so no code may decide by them.

    Behind the Rust relay every caller is 127.0.0.1, Host is rewritten, and X-Forwarded-For / -Proto
    are whatever the caller sent: no request.client, no request.url, no request.base_url.
    """
    app = RELAY_DIR / "app"
    routes = list((app / "routes" / "accounts").glob("*.py"))
    assert {"common.py", "auth.py", "me.py"} <= {module.name for module in routes}
    for module in (*routes, *(app / "signin").glob("*.py"), app / "users.py"):
        tree = ast.parse(module.read_text(encoding="utf-8"))
        assert not {"client", "url", "base_url"} & {
            node.attr for node in ast.walk(tree) if isinstance(node, ast.Attribute)
        }, module
        names = {
            node.value.lower()
            for node in ast.walk(tree)
            if isinstance(node, ast.Constant) and isinstance(node.value, str)
        }
        assert (
            not {"x-forwarded-for", "x-forwarded-proto", "x-forwarded-host", "x-real-ip", "forwarded", "host"} & names
        ), module
