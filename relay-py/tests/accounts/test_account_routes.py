"""The signed-in user's own account: name, password, sign out everywhere, delete, and what others cannot reach."""

import asyncio
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from functools import partial

from app import background, config, photos, signin, store
from app.routes import accounts
from harness import JPEG, events
from in_process import ask, new_session, run

from .helpers import (
    DELETE,
    DENIED,
    LOG,
    PASSWORD,
    ROTATE,
    STAMP,
    bearer,
    change_password,
    cli,
    delete_account,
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
    stored_code,
    wait_until,
)

BEARER_ROUTES = [("GET", "/v1/me"), ("PATCH", "/v1/me"), ("POST", PASSWORD), ("POST", ROTATE), ("POST", DELETE)]


def test_me_and_rename(client):
    """A rename changes what people see, not the name in the log, and no token dies for it.

    `signup` makes the user, and `me` has to show the very account that the sign-up has returned. The new name goes to
    `PATCH /v1/me`: the route tidies it with `clean_name`, the rule that a sign-up uses too, and stores it with
    `rename_account`. Names that cannot be shown are refused and leave the good one in place. The last login gives out
    the same token as the sign-up, so nobody was signed out.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    seen = me(client, user.token)
    assert seen.status_code == 200 and seen.json() == user.account and seen.headers["cache-control"] == "no-store"
    renamed = client.patch("/v1/me", headers=user.headers, json={"name": "  Countess Ada "})
    assert renamed.status_code == 200 and renamed.json() == user.account | {"name": "Countess Ada"}
    for bad in ("", "   ", "x" * 81, "a\tb", "evil\x1b[2J"):
        refused(client.patch("/v1/me", headers=user.headers, json={"name": bad}), 422, "invalid_name")
    assert me(client, user.token).json()["name"] == "Countess Ada"
    # users.name, what the relays log and what app.pair goes by, is not the display name
    assert (
        one(client, "select name from users where id = %s", (user.id,))["name"] == f"acct-{uuid.UUID(user.id).hex[:8]}"
    )
    assert signed_in(login(client, user.email, user.password)).token == user.token  # and a rename kills no token


def test_a_bad_token_gets_the_401_it_always_got(client):
    """Byte for byte the refusal of the routes older than accounts, before anything of the body is read.

    The test first collects tokens that were good once or never: it signs users up, deletes one of them and signs
    another out everywhere. `GET /v1/sessions`, a route from before accounts, shows what the refusal has to look like.
    Each bad token then goes to each route of `BEARER_ROUTES`, with a body that would be right, so only the token can be
    the reason. All these routes begin with `current_user`, the one place where a token is checked. At the end the
    account is as it was, and its real token still works.

    Args:
        client (TestClient): The relay, in process.
    """
    user, other, gone = signup(client), signup(client), signup(client)
    assert delete_account(client, gone.token, gone.password).status_code == 204
    fresh = signed_in(client.post(ROTATE, headers=user.headers))  # user.token is now a token of an old version
    uid = uuid.UUID(user.id).hex
    before_accounts = client.get("/v1/sessions")
    assert before_accounts.status_code == 401 and before_accounts.content == DENIED
    bad = [
        None,
        "",
        "Bearer",
        "Bearer ",
        "Basic dXNlcjpwYXNz",
        "Bearer not-a-token",
        fresh.token,
        f"Bearer {uid}",
        f"Bearer {uid}.",
        f"Bearer {uid}.{'0' * 64}",
        f"Bearer {user.token}",
        f"Bearer {gone.token}",
        f"Bearer {fresh.token}0",
        f"Bearer {uid}.{other.token.split('.')[1]}",  # this id, another user's signature
        "Bearer " + secret(config.make_token(uuid.uuid4(), 1)),  # signed with the relay's secret, for nobody
        f"Bearer {uid}.é".encode("latin-1"),
    ]
    body = {
        "name": "Mallory",
        "current_password": user.password,
        "new_password": new_password(),
    }  # good for every route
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
    """The token alone changes nothing, and the reply carries the one token that still works.

    `signup` gives a user with a token, and the requests that have to fail come first: wrong current passwords, then new
    ones that are too weak. The change that counts goes through `set_password`, which also raises the token version, a
    number in the user's row that is signed into every token. Then the route calls `users.forget`, and that is why `me`
    refuses the old token on the very next request. Later the test logs in with the new password written in other
    characters, and changes it once more to see the same thing happen again.

    Args:
        client (TestClient): The relay, in process.
    """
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
    # the old token changes nothing back
    assert change_password(client, user.token, new, user.password).status_code == 401
    refused(login(client, user.email, user.password), 401, "invalid_credentials")
    assert signed_in(login(client, user.email, secret("New-pass-123"))).token == done.token
    # typed in ASCII this time
    again = signed_in(change_password(client, done.token, secret("New-pass-123"), new_password()))
    assert again.token not in (user.token, done.token) and me(client, done.token).status_code == 401


def test_five_wrong_current_passwords_lock_that_user_and_only_that_user(client):
    """Guesses made with a stolen token are counted per user, apart from those of the login.

    Two users sign up, and the wrong guesses of the first go in turn to the route that deletes the account and to the
    one that changes the password. `check_current_password` lets `gate` count each of them under the user's id before it
    looks at the password. So the right password is refused now as well, while the login, which counts by email, still
    works. Then the test empties the count by hand and shows what does not lock anybody: a request without a password is
    no guess, and the right password wipes the count.

    Args:
        client (TestClient): The relay, in process.
    """
    user, other = signup(client), signup(client)
    for n in range(5):  # the routes that ask for the current password share one count
        wrong = (
            change_password(client, user.token, new_password(), new_password())
            if n % 2
            else delete_account(client, user.token, new_password())
        )
        refused(wrong, 403, "wrong_password")
    locked = refused(change_password(client, user.token, user.password, new_password()), 429, "too_many_attempts")
    assert 895 <= int(locked.headers["retry-after"]) <= 900
    refused(delete_account(client, user.token, user.password), 429, "too_many_attempts")  # even with the right one
    assert me(client, user.token).status_code == 200  # still signed in, nothing changed
    signed_in(login(client, user.email, user.password))  # the count is the user's, not the email's
    signed_in(change_password(client, other.token, other.password, new_password()))  # nobody else is locked

    signin.throttle._attempts.clear()
    refused(delete_account(client, user.token, None), 403, "wrong_password")  # no password given: no guess counted
    assert user.id not in signin.throttle._attempts
    for _ in range(4):
        refused(change_password(client, user.token, new_password(), new_password()), 403, "wrong_password")
    signed_in(change_password(client, user.token, user.password, new_password()))  # the right one clears the count
    assert user.id not in signin.throttle._attempts


def test_rotate_signs_out_everywhere(client):
    """The old token dies and the new one works on the very next request. The password stays.

    Each round of the loop uses the token that the round before has given, and sends another kind of body, which the
    route must not care about. In the relay `rotate` raises the token version in the database and then calls
    `users.forget`, so the token check has to read the row again. The two calls of `me` show both sides of it. At the
    end the version has moved once for every round, and not for the tries with a dead token in between.

    Args:
        client (TestClient): The relay, in process.
    """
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
    """The old row must not be cached late: it would keep the dead token alive for 30 seconds.

    The race: a request's token check reads the user row, a rotate lands, the read comes back with
    the old row.

    `held_once` takes the place of `get_user` once the user has signed up. A second thread sends `GET /v1/me`, and its
    token check stops with the old row in its hands. Meanwhile the test signs out everywhere from its own thread, and
    only then lets the first request go on. In the relay both are tasks on one event loop, the thread that serves all
    the requests in turn. `_user_row` notices that `users.forget` was called while it was reading, and does not remember
    what it read. The last two requests prove it: the old token is dead, the new one works.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Holds the first read back.
    """
    user = signup(client)
    read, release, real = threading.Event(), threading.Event(), store.accounts.get_user

    async def held_once(user_id):
        """Read the row, and keep the first one back until the rotate is over.

        The token check reaches it through `_user_row`, where `get_user` would be called. The first call tells the test
        through `read` that it has its row, then sleeps in short steps, which leaves the event loop free for the request
        that signs out everywhere. Every later call goes straight through. The test ends the wait from its own thread,
        with `release`.

        Args:
            user_id (uuid.UUID): The user looked up.

        Returns:
            dict | None: The row as it was when it was read.
        """
        row = await real(user_id)
        if not read.is_set():  # the first read: version 1, held back until the rotate is over
            read.set()
            while not release.is_set():
                await asyncio.sleep(0.005)
        return row

    monkeypatch.setattr(store.accounts, "get_user", held_once)
    with ThreadPoolExecutor(1) as thread:
        in_flight = thread.submit(me, client, user.token)
        assert read.wait(5)
        fresh = signed_in(client.post(ROTATE, headers=user.headers))
        release.set()
        assert in_flight.result().status_code == 200  # in flight with a token that was good when it was read
    assert me(client, user.token).status_code == 401  # not 30 more seconds of the old token
    assert me(client, fresh.token).status_code == 200  # and not 30 seconds without the new one


def waiting_sweeps() -> int:
    """Count the second sweeps of deleted accounts that have not ended.

    The tests of the deletion ask this after the reply has come, because the relay does not let the user wait for the
    second sweep of the photos. `spawn` has started that task and keeps it in `_tasks` until it ends. The set belongs to
    the relay's event loop, which may change it from its own thread at any moment, so the tasks are counted in a copy.

    Returns:
        int: The tasks of app.background that run `_sweep_later`, still waiting or at work.
    """
    return sum(task.get_coro().__name__ == accounts.me._sweep_later.__name__ for task in list(background._tasks))


def test_deleting_the_account_removes_its_rows_and_its_photos(client, monkeypatch):
    """Everything of this user goes, a photo uploaded late included, and nothing of anyone else's.

    Two users sign up, and `life` gives each of them a session, an answered ask and a photo. Every try without the right
    password comes first and has to leave all of it in place. Then `sweep` takes the place of `photos.delete_photos`,
    and the account is deleted: the relay removes the rows, empties the photo store, answers, and sweeps a second time
    in a task of its own. Once `wait_until` has seen that task end, neither rows nor photos are left. A new account
    under the same address shows that the old token, the old reset code and the old history open nothing in it. The
    bystander has lost nothing.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Puts 0.3 s before the second sweep (conftest.py: none) and watches both.
    """
    monkeypatch.setattr(accounts.me, "SWEEP_AFTER_S", 0.3)
    user, bystander = signup(client), signup(client)
    mine, theirs = life(client, user.headers), life(client, bystander.headers)
    reset_code = stored_code(client, "reset", email=user.email)
    everything = {"users": 1, "sessions": 1, "asks": 1, "llm_calls": 1, "questions": 1, "attempts": 1}

    # The token alone does not delete an account that has a password.
    for body in (
        {},
        {"json": {}},
        {"json": {"current_password": None}},
        {"json": {"current_password": ""}},
        {"json": {"current_password": new_password()}},
        {"json": {"current_password": bystander.password}},
    ):
        refused(client.post(DELETE, headers=user.headers, **body), 403, "wrong_password")
    assert rows_left(client, user.id, mine) == everything and photo_exists(client, mine.photo)

    # An ask that was in flight on the Rust relay uploads its photo after the first sweep.
    late = photos.image_key(uuid.UUID(mine.session), uuid.uuid4(), 1)
    sweeps, real = [], photos.delete_photos

    async def sweep(sessions):
        """Delete the photos and note when. After the first time, upload one more.

        The relay calls it in place of `photos.delete_photos`: once before it answers the deletion, and once from the
        task `_sweep_later`. The extra upload stands for an ask that was still running on the Rust relay when the
        account went: its photo arrives too late for the first sweep. Only the second call can remove it, and the test
        looks for it in the photo store at the end. The upload runs on a thread, so the relay's event loop stays free.

        Args:
            sessions (list[uuid.UUID]): The sessions of the deleted account.
        """
        await real(sessions)
        sweeps.append((time.monotonic(), [str(session) for session in sessions]))
        if len(sweeps) == 1:
            await asyncio.to_thread(partial(photos.s3().put_object, Bucket=config.S3_BUCKET, Key=late, Body=JPEG))

    monkeypatch.setattr(photos, "delete_photos", sweep)
    gone = delete_account(client, user.token, user.password)
    assert gone.status_code == 204 and gone.content == b"" and gone.headers["cache-control"] == "no-store"
    assert len(sweeps) == 1 and waiting_sweeps() == 1  # the reply does not wait for the second sweep
    wait_until(lambda: len(sweeps) == 2 and not waiting_sweeps())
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
    monkeypatch.setattr(photos, "delete_photos", real)
    assert delete_account(client, reborn.token, reborn.password).status_code == 204
    assert not waiting_sweeps()  # no session: nothing to sweep later


def test_an_account_is_deleted_even_when_the_photo_store_is_down(client, monkeypatch):
    """The rows go either way: the user gets the 204, the log gets the two failed sweeps.

    `signup` and `life` make a user with a photo, then `down` takes the place of `photos.delete_photos`. The deletion
    reaches it twice: before the reply, and again in the task behind it, which starts without a pause here.
    `_delete_photos` in `me.py` catches the error both times and writes it to the log, and the test looks for both lines
    in `LOG`. The photo itself is still in the store, so at the end the test takes its changes back and deletes it for
    real.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Takes the photo store down, and puts it back for the cleanup.
    """
    user = signup(client)
    mine = life(client, user.headers)

    async def down(sessions):
        """Fail the way an unreachable photo store does.

        For this one test it stands where `photos.delete_photos` was. `_delete_photos` in `me.py` calls it from the
        route and again from the later sweep, and catches what it raises. Without that catch the user would see an error
        for an account that is already gone.

        Args:
            sessions (list[uuid.UUID]): The sessions to empty.

        Raises:
            ConnectionError: Always.
        """
        raise ConnectionError("photo store down")

    monkeypatch.setattr(accounts.me, "SWEEP_AFTER_S", 0.0)
    monkeypatch.setattr(photos, "delete_photos", down)
    assert delete_account(client, user.token, user.password).status_code == 204
    assert rows_left(client, user.id, mine)["users"] == 0 and me(client, user.token).status_code == 401
    wait_until(lambda: not waiting_sweeps())
    assert sum(line.startswith("ERROR relay.accounts account delete: photos not deleted") for line in LOG[-8:]) == 2
    monkeypatch.undo()
    run(client, photos.delete_photos, [uuid.UUID(mine.session)])  # leave the bucket as it was found


def test_users_cannot_read_or_change_each_other(client):
    """What belongs to someone else answers as if it did not exist, and one user's changes spare the other.

    Two users sign up, and `life` gives Bob a session, a question and a photo. With her own token Ada then tries Bob's
    password, Bob's id in front of her signature, and the addresses of his session, his photo and his question. The
    older routes look a session or a question up together with the caller's id, so Bob's are simply not found for her.
    In the end Ada signs out everywhere and deletes her account, and after each of these steps Bob's token still shows
    the same account.

    Args:
        client (TestClient): The relay, in process.
    """
    ada, bob = signup(client, name="Ada"), signup(client, name="Bob")
    bobs = life(client, bob.headers)
    assert me(client, ada.token).json() == ada.account and me(client, bob.token).json() == bob.account
    # Every account route acts on the caller's own account: there is no id to swap. What Ada's token can try:
    assert client.patch("/v1/me", headers=ada.headers, json={"name": "Mallory"}).json()["id"] == ada.id
    refused(change_password(client, ada.token, bob.password, new_password()), 403, "wrong_password")  # Bob's password
    refused(delete_account(client, ada.token, bob.password), 403, "wrong_password")
    # Bob's id, her signature
    assert me(client, f"{uuid.UUID(bob.id).hex}.{ada.token.split('.')[1]}").status_code == 401
    assert client.get(f"/v1/sessions/{bobs.session}", headers=ada.headers).status_code == 404
    assert client.get(f"/v1/questions/{bobs.question}/image", headers=ada.headers).status_code == 404
    assert (
        client.post(
            "/v1/practice/attempts", headers=ada.headers, json={"question_id": bobs.question, "given": "A"}
        ).status_code
        == 404
    )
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
    """A name and a token are all such a user has: the old routes, a rename, pairing again, the deletion.

    `pair_token` makes the user with the real command, as on the owner's Mac. The test then does what such a user can
    do, from asking a question to deleting the account, and pairs again in between to see that the command and the relay
    agree on the token. A rename changes only the name that is shown: `app.pair` goes by `users.name` and finds the same
    user. Signing out everywhere raises the token version, so the next pairing prints another token. The deletion needs
    the token and nothing else.

    Args:
        client (TestClient): The relay, in process.
    """
    name = "pair-" + uuid.uuid4().hex[:8]

    def pair_token() -> str:
        """Pair by name on the command line, as for a new phone.

        The test calls it when the user does not exist yet, after the rename, and after the sign-out everywhere. Each
        time `app.pair` runs as a process of its own, finds the user by its name or makes it, and signs a token for the
        version in the row. The test waits for the process to end. The command prints the token in clear, so it goes to
        `secret` like every other.

        Returns:
            str: The token it prints.
        """
        made = cli("--name", name, "--print-token", module="app.pair")
        assert made.returncode == 0, made.stderr
        secret(made.stdout.strip().split(".")[1])
        return secret(made.stdout.strip())

    token = pair_token()
    account = me(client, token).json()
    assert account == {
        "id": account["id"],
        "name": name,
        "email": None,
        "methods": [],
        "passkeys": [],
        "created_at": account["created_at"],
    } and STAMP.fullmatch(account["created_at"])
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
    assert rows_left(client, account["id"], mine) == dict.fromkeys(
        ("users", "sessions", "asks", "llm_calls", "questions", "attempts"), 0
    )


def test_a_session_nobody_asked_in_is_not_history(client):
    """The app opens a session at every launch: the list would fill up with empty ones.

    `life` uses one session, then the test opens more empty ones than the list has room for. `list_sessions` in `store`
    leaves the empty ones out before it cuts the list at 50. Done the other way round the used session would be missing
    here, because it is the oldest. An ask in one of the empty sessions then puts that one at the top.

    Args:
        client (TestClient): The relay, in process.
    """
    user = signup(client)
    asked = life(client, user.headers).session
    empty = [new_session(client, user.headers) for _ in range(55)]  # the app opens one at every launch
    listed = client.get("/v1/sessions", headers=user.headers).json()
    assert [row["id"] for row in listed] == [asked] and listed[0]["asks"] == 1
    # it exists, it is just not history
    assert client.get(f"/v1/sessions/{empty[-1]}", headers=user.headers).status_code == 200
    later = empty[-1]
    assert events(ask(client, user.headers, later))[-1][1]["status"] == "answered"
    assert [row["id"] for row in client.get("/v1/sessions", headers=user.headers).json()] == [later, asked]


def test_the_page_is_never_shown_in_a_frame(client):
    """Inside another site's frame a click can be steered (sign out everywhere, remove a passkey).

    No user is needed, because everybody may open the page: the sign-in happens on it. `index` in `app/main.py` sends
    the file and adds `PAGE_HEADERS` to the reply. A browser reads these two headers before it shows the page, and then
    refuses to put it inside another one.

    Args:
        client (TestClient): The relay, in process.
    """
    page = client.get("/")
    assert page.status_code == 200 and page.headers["content-type"].startswith("text/html")
    assert page.headers["x-frame-options"] == "DENY"
    assert page.headers["content-security-policy"] == "frame-ancestors 'none'"
