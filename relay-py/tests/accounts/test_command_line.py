"""The command line of the Mac's owner: app.account (invite, reset, list, disable, enable) and app.purge."""

import re
import subprocess
import uuid
from functools import partial

from app import config, signin, store, users
from in_process import run

from .helpers import (
    CODE,
    SIGNUP,
    cli,
    code_row,
    invite,
    life,
    login,
    me,
    new_email,
    new_password,
    one,
    photo_exists,
    refused,
    reset,
    rows_left,
    secret,
    signed_in,
    signup,
    signup_body,
    stored_code,
)
from .identity_providers import fresh_nonce, id_token, make_claims, sign_in_with


def ran(done: subprocess.CompletedProcess) -> str:
    """Check that a command succeeded.

    Args:
        done (subprocess.CompletedProcess): The finished command.

    Returns:
        str: What it printed.
    """
    assert done.returncode == 0, done.stderr
    return done.stdout


def failed(done: subprocess.CompletedProcess, *said: str) -> None:
    """Check that a command gave up: status 1, the reason on stderr, nothing on stdout.

    Args:
        done (subprocess.CompletedProcess): The finished command.
        *said (str): Words the reason must hold.
    """
    assert done.returncode == 1 and done.stdout == "" and all(text in done.stderr for text in said), done


def printed_code(out: str) -> str:
    """Find the code a command printed, the same one wherever it stands.

    Args:
        out (str): What the command printed.

    Returns:
        str: The code.
    """
    codes = set(CODE.findall(out))
    assert len(codes) == 1, out
    return secret(codes.pop())


def codes_stored(client) -> int:
    """Count the one-time codes in the database: a command that gave up must add none.

    Args:
        client (TestClient): The relay, in process.

    Returns:
        int: Codes of every kind, used and expired ones included.
    """
    return one(client, "select count(*) as n from auth_codes")["n"]


def test_cli_invite_prints_a_code_that_makes_one_account(client):
    """The code, the link for the phone and the one for the Mac's page are the same invite, good for 24 hours.

    Args:
        client (TestClient): The relay, in process.
    """
    out = ran(cli("invite", "--url", "https://mac.example.ts.net/"))
    code = printed_code(out)
    assert f"Invite code: {code}\n" in out and "\u2588" in out  # the QR code, drawn in blocks
    assert f"\n  askrelay://account?url=https%3A%2F%2Fmac.example.ts.net&invite={code}\n" in out
    assert f"\n  http://localhost:8000/#invite={code}\n" in out  # the Mac's page fills the code in from this
    row = code_row(client, code)
    assert row["kind"] == "invite" and row["email"] is None and row["used_at"] is None
    assert 24 * 3600 - 120 < row["seconds_left"] <= 24 * 3600
    assert (
        one(
            client,
            "select count(*) as n from auth_codes where code_hash = %s or code_hash = %s",
            (code, signin.codes.normalize_code(code)),
        )["n"]
        == 0
    )  # stored hashed
    made = signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 201, created=True)
    assert me(client, made.token).status_code == 200
    refused(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 403, "invite_invalid")

    # default --url: PUBLIC_URL, percent-encoded the way app.pair does it
    assert "askrelay://account?url=" + config.PUBLIC_URL.replace(":", "%3A").replace("/", "%2F") + "&invite=" in ran(
        cli("invite")
    )


def test_cli_invite_can_be_bound_to_an_email_and_given_a_lifetime(client):
    """The two options hold, and an option that makes no sense stores no code.

    Args:
        client (TestClient): The relay, in process.
    """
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
    """No code is made where it would open nothing: an unknown address, a disabled account.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    before = codes_stored(client)
    failed(cli("reset", new_email()), "no account with the email")
    failed(cli("reset", "not-an-email"), "not an email address")
    assert codes_stored(client) == before

    out = ran(cli("reset", user.email.upper(), "--url", "http://my-mac.local:8000"))
    code = printed_code(out)
    assert f"Reset code for {user.email!r}: {code}\n" in out and "\u2588" in out
    link = (
        f"askrelay://account?url=http%3A%2F%2Fmy-mac.local%3A8000&reset={code}&email={user.email.replace('@', '%40')}"
    )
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
    """An escape sequence or a new line in a name must not reach the terminal.

    A user chooses its display name, and app.pair takes any name.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    # a display name is printable (signup checks), quotes included
    ada = signup(client, name='Ada O\'Lovelace "the first"')
    hostile = "pair-\x1b[2J\n" + uuid.uuid4().hex[:6]  # app.pair takes any name: an escape sequence, a new line
    run(client, store.accounts.upsert_user, hostile)
    nonce = fresh_nonce(client)
    claims = make_claims("google", nonce)
    google = signed_in(
        sign_in_with(client, "google", id_token(claims), nonce, invite_code=invite(client)), created=True
    )
    off = signup(client)
    ran(cli("disable", off.email))

    out = ran(cli("list"))
    lines = out.splitlines()
    assert (
        lines[-1] == f"{one(client, 'select count(*) as n from users')['n']} user(s)"
        and len(lines) == int(lines[-1].split()[0]) + 1
    )
    assert "\x1b" not in out and "scrypt$" not in out and all(line.isprintable() for line in lines)

    def line_of(text: str) -> str:
        """Find the one line of the list that holds a text.

        Args:
            text (str): A name or an email, as the list prints it.

        Returns:
            str: The line.
        """
        found = [line for line in lines if text in line]
        assert len(found) == 1, (text, found)
        return found[0]

    name = f"acct-{uuid.UUID(ada.id).hex[:8]}"
    assert line_of(repr(name)).split("  ")[:5] == [
        repr(name),
        f"email={ada.email!r}",
        f"name={ada.account['name']!r}",
        "sign-in=password",
        "active",
    ]
    assert line_of(repr(hostile)).split("  ")[1:5] == ["email=-", "name=-", "sign-in=pairing token only", "active"]
    assert "sign-in=google  active" in line_of(repr(google.email))
    assert "sign-in=password  DISABLED" in line_of(repr(off.email))
    assert re.fullmatch(r".*  since \d{4}-\d\d-\d\d", line_of(repr(name)))


def test_cli_disable_and_enable(client):
    """Disabling ends every token and every way in. Enabling gives back the way in, not the tokens.

    Args:
        client (TestClient): The relay, in process.
    """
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
    # nor the token of the new version
    assert me(client, secret(config.make_token(uuid.UUID(user.id), 2))).status_code == 401
    refused(
        reset(client, user.email, stored_code(client, "reset", email=user.email), new_password()),
        403,
        "account_disabled",
    )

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
    """Every other code stays, and so do the sessions that are not old. One session purged by id touches no code.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    kept_session = life(client, user.headers)
    old = [stored_code(client, kind, email=user.email, ttl=-86400 - 60) for kind in ("invite", "reset")]
    app_code = secret(uuid.uuid4().hex)
    run(
        client,
        partial(
            store.codes.insert_code, signin.codes.hash_code(app_code), "app", -86400 - 60, user_id=uuid.UUID(user.id)
        ),
    )
    used = invite(client)
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=used)), 201, created=True)
    recent = [
        stored_code(client, "invite", ttl=-86400 + 60),
        stored_code(client, "reset", email=user.email, ttl=-1),
        stored_code(client, "invite", ttl=3600),
        used,
    ]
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
