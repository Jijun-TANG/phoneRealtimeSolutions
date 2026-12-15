"""Email and password: sign up with an invite, log in, set a new password with a code from the Mac."""

import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager

import pytest

from app import config, signin, store
from harness import events
from in_process import ask, new_session, run

from .helpers import (
    LOG,
    SIGNUP,
    code_row,
    invite,
    login,
    me,
    new_email,
    new_password,
    one,
    refused,
    reset,
    secret,
    signed_in,
    signup,
    signup_body,
    stored_code,
    wait_until,
)
from .identity_providers import fresh_nonce, id_token, make_claims, sign_in_with


@contextmanager
def held_hashes(monkeypatch):
    """Hold every scrypt until the block ends, or until `release.set()`.

    Lets requests pile up in the queue, or line up behind a check they have all passed.

    The tests of this file in which two requests have to meet, and the one with the full queue, send their requests from
    other threads inside this block. scrypt, the slow hash for passwords, runs on threads of its own in the relay. There
    `held` keeps each hash waiting, while the event loop, the thread that serves all the requests in turn, goes on with
    everything else. The test watches `signin.passwords._hashing` until enough requests have come that far, and then
    sets the release.

    Args:
        monkeypatch (pytest.MonkeyPatch): Wraps `_scrypt` for the length of the block.

    Yields:
        threading.Event: The release.
    """
    release, real = threading.Event(), signin.passwords._scrypt

    def held(*args):
        """Wait for the release, 20 s at most, then compute the real hash.

        While the block of `held_hashes` is open, `_hash_password` and `_check_password` both end up here, on one of the
        relay's hash threads. Two waiting hashes take all these threads, and further ones line up behind them. The limit
        of 20 seconds matters when a check fails inside the block: Python then waits for the test's own threads before
        it comes to the release, and only this limit lets their replies come.

        Args:
            *args (object): What `_scrypt` takes.

        Returns:
            bytes: The hash.
        """
        release.wait(20)
        return real(*args)

    with monkeypatch.context() as patch:
        patch.setattr(signin.passwords, "_scrypt", held)
        try:
            yield release
        finally:
            release.set()


# ------------------------------------------------------------------------------------------ sign up


def test_signup_makes_an_account_whose_token_is_the_relays_ordinary_token(client):
    """One sign-up from all sides: the reply, the row, the token on an older route, the log line.

    Other tests get their users from `signup`; this one writes the request itself, with capitals and spaces that the
    relay has to tidy up. `signed_in` checks the reply, and the test then looks at the row behind it in the database.
    After that the new token opens a session and sends an ask, on routes that are older than accounts. The fake model
    answers, and the line in the log names the user by `users.name`, never by the email.

    Args:
        client (TestClient): The relay, in process.
    """
    email, password = new_email(), new_password()
    typed = invite(client).lower().replace("-", " ")  # typed by hand: case, the dash and spaces do not count
    response = client.post(
        SIGNUP,
        json={
            "email": f"  {email.upper()} ",
            "password": password,
            "name": "  Ada Lovelace ",
            "invite_code": f" {typed} ",
        },
    )
    user = signed_in(response, 201, created=True)
    assert response.headers["cache-control"] == "no-store"
    assert user.account == {
        "id": user.id,
        "name": "Ada Lovelace",
        "email": email,
        "methods": ["password"],
        "passkeys": [],
        "created_at": user.account["created_at"],
    }
    assert me(client, user.token).json() == user.account

    row = one(client, "select name, email, password_hash, token_version from users where id = %s", (user.id,))
    # what the relays log is not the email
    assert row["name"] == f"acct-{uuid.UUID(user.id).hex[:8]}" and row["email"] == email
    assert row["password_hash"].startswith("scrypt$4$8$3$") and password not in row["password_hash"]
    assert user.token == config.make_token(uuid.UUID(user.id), 1)  # the format every phone already holds

    done = events(ask(client, user.headers, new_session(client, user.headers)))[-1][1]  # every existing route takes it
    assert done["status"] == "answered"
    assert any(
        line.endswith(
            f"relay ask user={row['name']} ask={done['ask_id']} deadline=10s model=fake status=answered "
            f"ttfa_ms={done['ttfa_ms']} total_ms={done['total_ms']} overhead_ms={done['overhead_ms']}"
        )
        for line in LOG
    )


@pytest.mark.parametrize(
    "field, value, code",
    [
        ("email", "not-an-email", "invalid_email"),
        ("email", "ada@example", "invalid_email"),
        ("email", "", "invalid_email"),
        ("email", "a da@example.org", "invalid_email"),
        ("email", "a@b@example.org", "invalid_email"),
        ("email", "x" * 250 + "@b.co", "invalid_email"),
        ("password", "1234567", "weak_password"),
        ("password", "x" * 129, "weak_password"),
        ("password", "the email", "weak_password"),
        ("name", "", "invalid_name"),
        ("name", "   ", "invalid_name"),
        ("name", "x" * 81, "invalid_name"),
        ("name", "a\nb", "invalid_name"),
    ],
)
def test_signup_says_what_is_wrong_and_keeps_the_invite(client, field, value, code):
    """A mistake in the form costs nothing: corrected, it goes through with the same invite.

    pytest runs this once for every line of the table above it. `signup_body` writes a form that would work, and one
    field of it is replaced. The route checks the email, the password and the name before it looks at the code, and
    hashes the password only after that. The corrected form is then sent with the same code and makes the account.

    Args:
        client (TestClient): The relay, in process.
        field (str): The field that is wrong.
        value (str): What it holds. "the email" stands for the email of the same form.
        code (str): The machine code that names the mistake.
    """
    body = signup_body(client)
    wrong = body | {field: body["email"].upper() if value == "the email" else value}
    refused(client.post(SIGNUP, json=wrong), 422, code)
    assert code_row(client, body["invite_code"])["used_at"] is None
    signed_in(client.post(SIGNUP, json=body), 201, created=True)


def test_an_invite_makes_one_account(client):
    """Unknown, expired, used, or a reset code: one refusal for all. The table holds only hashes.

    The codes that cannot work are tried first, each in a form that is otherwise good. The relay looks a code up by its
    hash in `find_code`, and one that is unknown, too old or made for a reset is not found there. The good code works
    once: `create_account` marks it as used in the transaction that writes the account, so that both happen or neither.
    In the last sign-up the code is typed with letters that look like digits, and `normalize_code` turns them back.

    Args:
        client (TestClient): The relay, in process.
    """
    for bad in ("ZZZZZ-ZZZZZ", "", "x" * 3000, invite(client, ttl=-1), stored_code(client, "reset", email=new_email())):
        refused(client.post(SIGNUP, json=signup_body(client, invite_code=bad)), 403, "invite_invalid")
    code = invite(client)
    assert code_row(client, code)["used_at"] is None
    assert (
        one(
            client,
            "select count(*) as n from auth_codes where code_hash in (%s, %s)",
            (code, signin.codes.normalize_code(code)),
        )["n"]
        == 0
    )  # stored hashed: the code itself is not in the table
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 201, created=True)
    assert code_row(client, code)["used_at"] is not None
    refused(client.post(SIGNUP, json=signup_body(client, invite_code=code)), 403, "invite_invalid")  # reused

    # typed with the look-alikes: O for 0, I and L for 1
    stored_code(client, "invite", code="01A1B-CDEF0")
    signed_in(client.post(SIGNUP, json=signup_body(client, invite_code="oiaLb cdefO")), 201, created=True)


def test_a_signup_that_fails_does_not_burn_the_invite(client):
    """A taken email undoes the use of the invite, and is only admitted to someone who holds a good one.

    `signup` takes an address, and `signup_body` writes a second form with a code of its own. Sent with the taken
    address, it gets as far as `create_account`, which uses the code up, finds the email in use, and takes the whole
    transaction back. `code_row` shows the code unused, and the same form then works with its own address. The last
    requests come without a usable code and hear about the code alone.

    Args:
        client (TestClient): The relay, in process.
    """
    taken = signup(client)
    body = signup_body(client)
    refused(client.post(SIGNUP, json=body | {"email": taken.email}), 409, "email_in_use")
    refused(client.post(SIGNUP, json=body | {"email": f" {taken.email.upper()}"}), 409, "email_in_use")
    # The invite was consumed inside the transaction that found the email taken: rolled back with it.
    assert code_row(client, body["invite_code"])["used_at"] is None
    assert one(client, "select count(*) as n from users where email = %s", (taken.email,))["n"] == 1
    signed_in(client.post(SIGNUP, json=body), 201, created=True)
    # Without a good invite nothing is said about the email: 403, not 409.
    refused(
        client.post(SIGNUP, json=signup_body(client, email=taken.email, invite_code="ZZZZZ-ZZZZZ")),
        403,
        "invite_invalid",
    )
    refused(client.post(SIGNUP, json=body | {"email": taken.email}), 403, "invite_invalid")  # the invite is used by now


def test_one_invite_used_twice_at_the_same_moment_makes_one_account(client, monkeypatch):
    """Two sign-ups that both found the invite good still make one account: the write decides.

    Two threads send a sign-up with the same code for two different people. Both requests have passed `find_code` when
    `held_hashes` stops them at the hashing of the password. Let go, both reach `create_account`, each in a transaction
    of its own. There one statement marks the code as used and gives it to one of them; the other finds it gone, and its
    account is not written.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Holds both between the look at the invite and the write.
    """
    code = invite(client)
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(2) as threads:
        both = [threads.submit(client.post, SIGNUP, json=signup_body(client, invite_code=code)) for _ in range(2)]
        wait_until(lambda: signin.passwords._hashing == 2)  # both have looked at the invite and found it good
        release.set()
        replies = sorted(both, key=lambda reply: reply.result().status_code)
    signed_in(replies[0].result(), 201, created=True)
    refused(replies[1].result(), 403, "invite_invalid")


# ------------------------------------------------------------------------------------------- log in


def test_login_and_the_one_answer_to_every_wrong_guess(client, providers, monkeypatch):
    """Neither the reply nor the hashing it costs tells an unknown email from a wrong password.

    `signup` makes an account with a password, and a Google sign-in through `providers` one without. Then `_scrypt` is
    wrapped, so that each hash the relay computes leaves a note of its cost. `login` is tried with the right password
    first, then come the wrong tries one after the other. The relay computes one hash each time, even when there is no
    account to compare with, and the list of costs at the end proves it. So the time a reply takes does not betray
    whether an address is known.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
        monkeypatch (pytest.MonkeyPatch): Writes down the cost of every hash.
    """
    user = signup(client)
    nonce = fresh_nonce(client)
    google_email = new_email()  # an account that has no password at all
    signed_in(
        sign_in_with(
            client,
            "google",
            id_token(make_claims("google", nonce, email=google_email)),
            nonce,
            invite_code=invite(client),
        ),
        created=True,
    )

    costs, real = [], signin.passwords._scrypt
    monkeypatch.setattr(
        signin.passwords, "_scrypt", lambda password, salt, *cost: costs.append(cost) or real(password, salt, *cost)
    )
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
    """Two keyboards that spell one password in different characters open the same account.

    `signup` sets the password in full-width characters, and the logins type it in plain ones and as it was. The relay
    brings both to one form with `nfkc`: in `signin.validation.new_password` before the hash is stored, and in
    `check_password` of `common.py` before it is compared. The last login shows the limit of this: a small letter in
    place of a capital makes another password.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client, password=secret("Ｐａｓｓ-ｗｏｒｄ-１２３ﬁ"))  # full-width letters, a ligature
    assert signed_in(login(client, user.email, secret("Pass-word-123fi"))).id == user.id
    assert signed_in(login(client, user.email, user.password)).id == user.id
    refused(login(client, user.email, secret("pass-word-123fi")), 401, "invalid_credentials")  # case still counts


def test_five_wrong_passwords_lock_that_email_and_only_that_email(client):
    """The count hangs on the email alone: no spelling, no caller address and no missing account escapes it.

    Two users sign up, and the guesses for the first go through `login` one after the other. `email_login` lets `gate`
    count each of them in `signin.throttle` before the password is checked, so the sixth try is refused without a look
    at it. Nobody waits a quarter of an hour here: the test moves the time of the first guess into the past. The good
    login after it sets the count back to nothing, which the loop at the end confirms.

    Args:
        client (TestClient): The relay, in process.
    """
    user, other = signup(client), signup(client)
    for n in range(5):
        refused(
            login(client, user.email, new_password(), headers={"X-Forwarded-For": f"10.0.0.{n}"}),
            401,
            "invalid_credentials",
        )
    locked = refused(login(client, user.email, user.password), 429, "too_many_attempts")  # even the right password now
    assert 895 <= int(locked.headers["retry-after"]) <= 900
    # however the address is written, and wherever the request claims to come from
    refused(
        login(client, f" {user.email.upper()}", user.password, headers={"X-Forwarded-For": "203.0.113.9"}),
        429,
        "too_many_attempts",
    )
    signed_in(login(client, other.email, other.password))  # nobody else is locked

    ghost = new_email()  # an address without an account is locked the same way: the lock tells nothing either
    for _ in range(5):
        refused(login(client, ghost, new_password()), 401, "invalid_credentials")
    refused(login(client, ghost, new_password()), 429, "too_many_attempts")

    signin.throttle._attempts[user.email][0] -= 15 * 60  # a quarter of an hour after the first failure: one more try
    signed_in(login(client, user.email, user.password))
    for _ in range(2):  # a success starts the count again: 4 failures, a success, 4 failures, and still not locked
        for _ in range(4):
            refused(login(client, user.email, new_password()), 401, "invalid_credentials")
        signed_in(login(client, user.email, user.password))


def test_a_full_hash_queue_answers_busy_instead_of_queueing(client, monkeypatch):
    """Whoever is turned away loses nothing by it: no counted guess, no burned invite.

    A user and the form for a second one are prepared while hashing still works. Inside `held_hashes` ten threads then
    send logins, until every place on the hash threads and in the queue before them is taken. Then a login, a sign-up, a
    new password and a deletion are tried, and each is told at once that the relay is busy; these replies can come
    because the event loop itself is free. After the release the ten logins end as ordinary refusals. The user and the
    form get in at last, so being sent away has cost them nothing.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Holds ten hashes, as many as may run or wait.
    """
    user = signup(client)
    body = signup_body(client)
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(10) as threads:
        waiting = [threads.submit(login, client, new_email(), new_password()) for _ in range(10)]
        wait_until(lambda: signin.passwords._hashing == 10)  # 2 being computed, 8 waiting: full
        busy = refused(login(client, user.email, user.password), 429, "busy")
        assert busy.headers["retry-after"] == "2"
        refused(client.post(SIGNUP, json=body), 429, "busy")
        refused(
            client.post(
                "/v1/me/password",
                headers=user.headers,
                json={"current_password": user.password, "new_password": new_password()},
            ),
            429,
            "busy",
        )
        refused(
            client.post("/v1/me/delete", headers=user.headers, json={"current_password": user.password}), 429, "busy"
        )
        # turned away is not a failed guess
        assert user.email not in signin.throttle._attempts and user.id not in signin.throttle._attempts
        release.set()
        assert [reply.result().status_code for reply in waiting] == [401] * 10
    assert signin.passwords._hashing == 0
    signed_in(login(client, user.email, user.password))
    signed_in(client.post(SIGNUP, json=body), 201, created=True)  # the invite survived being turned away


def test_a_login_rehashes_a_password_stored_below_todays_cost(client, monkeypatch):
    """Raising the cost reaches each account at its next good login, and signs nobody out.

    `cheap_and_clean` has lowered the cost, so `signup` stores a cheap hash, and the test then raises the cost by one
    step. `email_login` asks `needs_rehash` once the password has proved right, and replaces the hash with
    `set_password`. The token version, the number that is signed into every token, stays as it is this time. The test
    reads the hash with `stored` around each login, and the last login finds nothing more to change.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Raises the cost of a new hash.
    """
    user = signup(client)

    def stored() -> str:
        """Read the password hash the account has now.

        The test reads it before the cost goes up, after a wrong password, and after each good login. No route of the
        relay ever sends the hash out, so it comes straight from the database, through `one`. The numbers at its start
        are the cost, and they tell whether the hash was made anew.

        Returns:
            str: Its cost included.
        """
        return one(client, "select password_hash from users where id = %s", (user.id,))["password_hash"]

    before = stored()
    assert before.startswith("scrypt$4$8$3$")
    monkeypatch.setattr(signin.passwords, "SCRYPT_LOG_N", 5)
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    assert stored() == before  # a wrong password changes nothing
    assert signed_in(login(client, user.email, user.password)).token == user.token  # no token dies for it
    assert stored().startswith("scrypt$5$8$3$")
    after = stored()
    signed_in(login(client, user.email, user.password))
    assert stored() == after and me(client, user.token).status_code == 200


def test_a_disabled_account_is_told_so_only_with_the_right_password(client):
    """A stranger learns nothing about the account, and enabling it revives no old token.

    The first `me` makes the token check remember the user. `set_disabled` then switches the account off in the
    database, as `app.account` would. A login reads the row afresh, and with the right password it comes as far as
    `signed_in` in `common.py`, which drops the remembered row before it refuses. That is why the old token is dead
    right after it. Enabled again, the user gets a token of the new version, which works on its first request.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    assert me(client, user.token).status_code == 200  # the token check remembers this row for 30 s
    assert run(client, store.accounts.set_disabled, user.email, "", True)["id"] == uuid.UUID(user.id)
    # nothing, to someone without the password
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(login(client, user.email, user.password), 403, "account_disabled")
    assert me(client, user.token).status_code == 401
    run(client, store.accounts.set_disabled, user.email, "", False)
    back = signed_in(login(client, user.email, user.password))
    assert back.token != user.token and me(client, back.token).status_code == 200  # at once, not 30 s later
    assert me(client, user.token).status_code == 401  # disabling moved the version: the old token stays dead


# -------------------------------------------------------------------------------------------- reset


def test_a_reset_code_sets_a_new_password_and_kills_every_token(client):
    """A code works for one email, once. Refused, it changes nothing; accepted, it ends all that came before.

    `signup` and `stored_code` prepare two users, with two codes for the first and one for the second. The requests that
    have to fail come first, and after them the code is still unused and the old token still good. The real reset goes
    through `store.accounts.reset_password`, which does all its work in one transaction, and then the route calls
    `users.forget`, so the old token dies without delay. What follows shows who else was hit: the spare code for the
    same email is dead, the code of the other user works.

    Args:
        client (TestClient): The relay, in process.
    """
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
    # nothing changed so far
    assert code_row(client, code)["used_at"] is None and me(client, user.token).status_code == 200

    done = signed_in(reset(client, f" {user.email.upper()} ", code.lower(), new))
    assert done.id == user.id and done.token != user.token and done.account["methods"] == ["password"]
    assert me(client, user.token).status_code == 401  # at once: no 30 seconds of the old token
    assert me(client, done.token).status_code == 200  # and the new one works at once
    refused(login(client, user.email, user.password), 401, "invalid_credentials")
    assert signed_in(login(client, user.email, new)).token == done.token

    refused(reset(client, user.email, code, new_password()), 403, "code_invalid")  # used
    # the other codes of this email died with it
    refused(reset(client, user.email, spare, new_password()), 403, "code_invalid")
    assert code_row(client, spare)["used_at"] is not None
    signed_in(login(client, user.email, new))  # the refused resets changed nothing
    # another email's code lives
    assert signed_in(reset(client, other.email, others_code, new_password())).id == other.id


def test_one_reset_code_used_twice_at_the_same_moment_resets_once(client, monkeypatch):
    """Of two resets that both found the code good, one sets its password and the version moves once.

    Two threads bring the same code, each with a password of its own. `held_hashes` stops them after both have found the
    code good and before either has written anything. Then both go into `reset_password`, where the statement that uses
    the code up serves only one of them. Nobody can say beforehand which one, so the test reads the winner from the
    replies and logs in with both passwords.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Holds both between the look at the code and the write.
    """
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    passwords = [new_password(), new_password()]
    with held_hashes(monkeypatch) as release, ThreadPoolExecutor(2) as threads:
        both = [threads.submit(reset, client, user.email, code, password) for password in passwords]
        wait_until(lambda: signin.passwords._hashing == 2)
        release.set()
        statuses = [reply.result().status_code for reply in both]
    assert sorted(statuses) == [200, 403]
    winner = passwords[statuses.index(200)]
    signed_in(login(client, user.email, winner))
    refused(login(client, user.email, passwords[1 - statuses.index(200)]), 401, "invalid_credentials")
    assert one(client, "select token_version from users where id = %s", (user.id,))["token_version"] == 2  # bumped once


def test_a_locked_email_is_still_reset_with_its_code_and_wrong_codes_lock_nothing(client):
    """The reset code stays the way out of a locked email.

    The page and the app send the user here ("…or reset the password with a code from the Mac"), and
    anyone who knows an address can lock it.

    Wrong logins lock the address first. The route `email_reset` never calls `gate`, which does the counting, so a wrong
    code is refused and leaves no trace, however many come. The good code, made by `stored_code`, therefore works in
    spite of the lock, and the route then clears the count for this email. The second user shows the same from the other
    side: after a row of wrong codes the password still opens the account.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    for _ in range(5):
        refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(login(client, user.email, user.password), 429, "too_many_attempts")  # locked, even for the right password
    for _ in range(6):  # wrong codes are refused one by one and never counted: 50 random bits are not guessed
        refused(reset(client, user.email, secret(signin.codes.new_code()), new_password()), 403, "code_invalid")
    code, new = stored_code(client, "reset", email=user.email), new_password()
    assert code_row(client, code)["used_at"] is None
    done = signed_in(reset(client, user.email, code, new))  # the code from the Mac works through the lock
    assert done.id == user.id and user.email not in signin.throttle._attempts  # and lifts it
    signed_in(login(client, user.email, new))

    other = signup(client)  # wrong reset codes lock nobody out of the password either
    for _ in range(6):
        refused(reset(client, other.email, secret(signin.codes.new_code()), new_password()), 403, "code_invalid")
    signed_in(login(client, other.email, other.password))
    assert other.email not in signin.throttle._attempts


def test_a_reset_meets_a_full_hash_queue_with_busy(client, monkeypatch):
    """Turned away, the reset keeps its code for the next try.

    Nothing is really queued: the test writes the number of a full queue into `_hashing`, and `hash_queue_full` goes by
    that number. The route asks it before it looks for the code, so `code_row` finds the code unused. With the number
    back at zero the same code sets a password.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Makes the queue look full.
    """
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    monkeypatch.setattr(signin.passwords, "_hashing", signin.passwords.HASH_WORKERS + signin.passwords.HASH_QUEUE)
    busy = refused(reset(client, user.email, code, new_password()), 429, "busy")
    assert busy.headers["retry-after"] == "2" and code_row(client, code)["used_at"] is None
    monkeypatch.setattr(signin.passwords, "_hashing", 0)
    signed_in(reset(client, user.email, code, new_password()))


def test_a_reset_code_does_not_open_a_disabled_account(client):
    """The refusal writes nothing: the code is still good once the account is enabled.

    First comes `signup`, then `stored_code`, then `set_disabled`: the code is good and the account is off.
    `reset_password` writes the new password first and learns from that very statement that the account is disabled, so
    it takes the whole transaction back. The row read through `one` shows that nothing stayed. Once the account is
    enabled the test sends the same code again, and now the password changes.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    code = stored_code(client, "reset", email=user.email)
    run(client, store.accounts.set_disabled, user.email, "", True)
    refused(reset(client, user.email, "ZZZZZ-ZZZZZ", new_password()), 403, "code_invalid")  # nothing, without the code
    new = new_password()
    refused(reset(client, user.email, code, new), 403, "account_disabled")
    row = one(client, "select password_hash, token_version from users where id = %s", (user.id,))
    # nothing was written (2: the disabling)
    assert code_row(client, code)["used_at"] is None and row["token_version"] == 2
    run(client, store.accounts.set_disabled, user.email, "", False)
    refused(login(client, user.email, new), 401, "invalid_credentials")
    signed_in(reset(client, user.email, code, new))  # enabled again, the code is still good
    signed_in(login(client, user.email, new))


def test_the_first_password_of_a_google_account_comes_from_a_reset_code(client, providers):
    """The token alone cannot set it, and once it is set both ways open the same account.

    `google` makes the account with the help of `providers`, so its row has no password. The route that changes a
    password wants the current one, and can only answer 409. A reset code from `stored_code` sets the first password
    instead. Two sign-ins follow, one with the password and one with Google: both lead to the same account, and the
    second gives out the very token that came with the reset.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    email, subject = new_email(), "google-" + uuid.uuid4().hex

    def google(**extra):
        """Sign in as the same Google user, with a new nonce each time.

        The test calls it first to make the account, and at the end to see that Google still opens it. Each call is a
        whole sign-in, from `fresh_nonce` through `make_claims` and `id_token` to `sign_in_with`. The subject, Google's
        id for the user, is the same in both, and by it the relay finds the account again.

        Args:
            **extra (str): `invite_code`, the first time.

        Returns:
            httpx.Response: The reply, not checked.
        """
        nonce = fresh_nonce(client)
        return sign_in_with(
            client, "google", id_token(make_claims("google", nonce, sub=subject, email=email)), nonce, **extra
        )

    user = signed_in(google(invite_code=invite(client)), created=True)
    # The token alone adds no way to sign in: there is no current password to give.
    refused(
        client.post(
            "/v1/me/password", headers=user.headers, json={"current_password": "", "new_password": new_password()}
        ),
        409,
        "no_password",
    )
    password = new_password()
    done = signed_in(reset(client, email, stored_code(client, "reset", email=email), password))
    assert done.id == user.id and done.account["methods"] == ["password", "google"]
    assert signed_in(login(client, email, password)).id == user.id
    assert signed_in(google()).token == done.token  # Google still opens the same account
