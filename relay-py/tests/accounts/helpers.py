"""What the account tests share: new users, the account routes as functions, checks of a reply.

Every email, password, code, nonce, ID token and relay token the tests use goes through `secret`:
test_log.py reads the log of the whole run and must find none of them.
Route numbers are those of BUILD_PLAN §6.5.
"""

import base64
import re
import subprocess
import sys
import time
import uuid
from functools import partial
from types import SimpleNamespace

from app import config, photos, signin, store
from harness import JPEG, RELAY_DIR, events
from in_process import ask, new_session, run

STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}Z")  # 2026-12-09T10:11:12.123456Z
CODE = re.compile(r"\b[0-9A-HJKMNP-TV-Z]{5}-[0-9A-HJKMNP-TV-Z]{5}\b")
DROP = object()  # in a dict of changes: leave this key out
SIGNUP, RESET, EXCHANGE = "/v1/auth/email/signup", "/v1/auth/email/reset", "/v1/auth/exchange"
PASSWORD, ROTATE, DELETE = "/v1/me/password", "/v1/me/tokens/rotate", "/v1/me/delete"
APP_CODE = "/v1/me/app-code"
DENIED = b'{"detail":"missing or invalid token"}'  # the token check's 401, as it was before accounts
RFC7636_VERIFIER, RFC7636_CHALLENGE = (
    "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
    "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
)


# ---------------------------------------------------------------------------- what must stay secret


SECRETS: set[str] = set()
LOG: list[str] = []


def secret(value: str) -> str:
    """Remember a value that the log must never hold.

    The confidential values of these tests come through here when they are made or handed out: `new_email`,
    `new_password`, `stored_code`, `signed_in`, `fresh_nonce` and many tests call it. Nothing is checked at that moment.
    At the very end `test_the_log_of_the_whole_run_holds_none_of_the_secrets` takes every value of `SECRETS` and looks
    for it in `LOG`. A value that was never passed in here could stand in the log, and nobody would notice.

    Args:
        value (str): An email, a password, a code, a nonce, a token.

    Returns:
        str: The same value, so that the call can stand where the value is used.
    """
    SECRETS.add(value)
    return value


def new_email() -> str:
    """Make an address nobody has used.

    `signup`, `signup_body` and `make_claims` take one for each new user, and a test takes one itself when it needs an
    address without an account. All the tests of a run share one database, in which an email belongs to one account
    only. A fixed address would therefore work for the first test and fail in the next.

    Returns:
        str: At example.org, the domain test_log.py looks for in the log.
    """
    return secret(f"u{uuid.uuid4().hex[:14]}@example.org")


def new_password() -> str:
    """Make a password nobody has used.

    It has two uses. It is the password of a new account, in `signup` and `signup_body`, and it is a wrong guess,
    because it cannot match anything that was set before. The relay gets both in clear, so both go to `secret` before
    they are sent.

    Returns:
        str: 35 characters, inside the limits of the rules.
    """
    return secret("pw-" + uuid.uuid4().hex)


def b64url(data: bytes) -> str:
    """Write bytes the way the routes spell them: base64url without padding.

    The two stand-ins use it for what they send: `Authenticator` for the parts of a passkey, `jwk` and `id_token` for
    the keys and tokens of Apple and Google. The relay reads such a text back with `unb64url` of
    `app/signin/encoding.py`. The same module holds the relay's own `b64url`, which these tests do not borrow, so a
    mistake in one of the two shows as a sign-in that fails.

    Args:
        data (bytes): A hash, an id, a key, a piece of JSON.

    Returns:
        str: The text.
    """
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


# ---------------------------------------------------------------- the database and the command line


def one(client, sql: str, params: tuple = ()) -> dict | None:
    """Run one statement on the relay's own database pool.

    With this a test looks behind a reply: what the row holds now, or whether there is one at all. The statement goes
    through `run` to the relay's event loop (the thread that serves all the requests in turn), because the pool, its
    open connections to the database, lives there. The test waits for the row. Every statement is committed at once, so
    what a test changes here is there for the next request.

    Args:
        client (TestClient): The relay, in process.
        sql (str): A select, or an update that returns something.
        params (tuple): Its values.

    Returns:
        dict | None: The first row by column name, None when there is none.
    """
    return run(client, store.db._one, sql, params)


def stored_code(client, kind: str, *, email=None, ttl=3600, code=None) -> str:
    """Put a code in the database the way the command line does.

    `invite` makes its codes with this, and the tests call it directly for reset codes and for codes that are too old.
    The steps are those of `_new_code` in `app/account.py`, without a second process: the code is brought to its normal
    spelling, hashed, and stored by `store.codes.insert_code`. For a reset the command line first looks whether the
    email has an account; here nobody asks. The test then sends the code to the relay, which finds the row by the same
    hash.

    Args:
        client (TestClient): The relay, in process.
        kind (str): `invite` or `reset`.
        email (str | None): The one address it works for. None, for an invite: any.
        ttl (int): Seconds it stays good. Negative: it has already expired.
        code (str | None): The code to store, None for a new one.

    Returns:
        str: The code as the command line shows it.
    """
    code = secret(code or signin.codes.new_code())
    secret(signin.codes.normalize_code(code))
    run(
        client,
        partial(
            store.codes.insert_code, signin.codes.hash_code(signin.codes.normalize_code(code)), kind, ttl, email=email
        ),
    )
    return code


def invite(client, **options) -> str:
    """Make an invite without running the command line.

    `signup` and `signup_body` call it for every account they are about to make, and tests call it themselves for a code
    that is too old or bound to one address. The code waits in the table `auth_codes` until an account is made with it,
    and is marked as used in the same transaction that writes the account: both happen, or neither. The tests of the
    command line fetch a code with `cli` instead, to see that a printed one works as well.

    Args:
        client (TestClient): The relay, in process.
        **options (str | int): `email`, `ttl` or `code`, as `stored_code` takes them.

    Returns:
        str: The code, good for one account.
    """
    return stored_code(client, "invite", **options)


def code_row(client, code: str) -> dict | None:
    """Look up an invite or reset code by its hash, as the relay does.

    Tests ask for the row right after a request. `used_at` tells them whether the code was used up, and after a refusal
    it has to be empty still. `test_command_line.py` also reads here for whom a code was made and how long it lives. App
    codes are not found this way, because nobody types them and they are hashed as they are: `app_code_row` in
    `test_app_codes.py` looks for those.

    Args:
        client (TestClient): The relay, in process.
        code (str): As shown or as typed: it is normalised first.

    Returns:
        dict | None: `kind`, `email`, `used_at`, `seconds_left`. None when the code is not stored.
    """
    return one(
        client,
        "select kind, email, used_at, extract(epoch from expires_at - now()) as seconds_left "
        "from auth_codes where code_hash = %s",
        (signin.codes.hash_code(signin.codes.normalize_code(code)),),
    )


def auth_headers(client, name: str) -> dict:
    """Make a user the way app.pair makes one: a name and a token, no email, no password.

    It calls the same function as `app.pair`, `store.accounts.upsert_user`, and signs the token itself: no request is
    sent and no process started. The tests of app codes and of passkeys need such a user to see what a token alone can
    do, and what it cannot. `auth` in `in_process.py` does the same for the tests outside this folder, which keep no
    list of secrets.

    Args:
        client (TestClient): The relay, in process.
        name (str): The name app.pair finds the user by.

    Returns:
        dict: The Authorization header with its token.
    """
    row = run(client, store.accounts.upsert_user, name)
    token = secret(config.make_token(row["id"], row["token_version"]))
    secret(token.split(".")[1])
    return bearer(token)


def cli(*args: str, module: str = "app.account") -> subprocess.CompletedProcess:
    """Run the command line as the Mac's owner does: its own process, the test database.

    The command shares the database with the relay under test, and nothing of its memory. Some tests are after exactly
    that: when the command returns, the relay may still remember the user as it was before. The settings come from the
    environment that `harness.py` has filled, so the command can only reach the test database. The test waits until the
    process has ended; in `test_command_line.py` the result then goes to `ran` or to `failed`.

    Args:
        *args (str): The command and its options.
        module (str): `app.account`, `app.pair` or `app.purge`.

    Returns:
        subprocess.CompletedProcess: Its exit status, and what it printed as text.

    Raises:
        subprocess.TimeoutExpired: It ran for more than 120 s.
    """
    return subprocess.run(
        [sys.executable, "-m", module, *args], cwd=RELAY_DIR, capture_output=True, text=True, timeout=120
    )


# ------------------------------------------------------------------------------------------- checks


def refused(response, status: int, code: str):
    """Check a refusal of an account route: {"detail": one sentence, "code": machine code}, nothing else.

    Nearly every request that has to fail ends up here, straight after it was sent. The form matters as much as the
    status: the app and the page choose their words by `code`, and show `detail` when they do not know the code. A bad
    token is the exception, because the token check keeps its older body: for that one the tests look at the status, or
    compare with `DENIED`.

    Args:
        response (httpx.Response): The reply.
        status (int): The status it must have.
        code (str): The machine code it must carry.

    Returns:
        httpx.Response: The same reply, for a look at its headers or its sentence.
    """
    assert response.status_code == status, response.text
    body = response.json()
    assert set(body) == {"detail", "code"} and body["code"] == code, body
    assert isinstance(body["detail"], str) and body["detail"].endswith(".") and "\n" not in body["detail"]
    return response


def signed_in(response, status: int = 200, created: bool = False, passkeys: int = 0) -> SimpleNamespace:
    """Check an AuthResult, field for field.

    Whichever way a user came in (password, Apple, Google, passkey, one-time code), the reply goes through here at once.
    What comes back is the user that the rest of the test works with: `headers` for the next requests, `id` for a look
    into the database. The token goes to `secret` on the way, so the log is searched for every token that the relay
    handed out. The function of the same name in `app/routes/accounts/common.py` is the counterpart: that one writes the
    reply, this one checks it.

    Args:
        response (httpx.Response): The reply of any route that signs in.
        status (int): The status it must have.
        created (bool): Whether it must say that the account is new.
        passkeys (int): How many passkeys the account must list.

    Returns:
        SimpleNamespace: The user: `token`, `headers`, `id`, `email`, and `account` as the relay sent it.
    """
    assert response.status_code == status, response.text
    body = response.json()
    assert set(body) == {"token", "account", "created"} and body["created"] is created
    account = body["account"]
    assert set(account) == {"id", "name", "email", "methods", "passkeys", "created_at"}
    assert uuid.UUID(account["id"]) and STAMP.fullmatch(account["created_at"]) and len(account["passkeys"]) == passkeys
    assert re.fullmatch(r"[0-9a-f]{32}\.[0-9a-f]{64}", body["token"]) and body["token"].startswith(
        uuid.UUID(account["id"]).hex
    )
    secret(body["token"])
    secret(body["token"].split(".")[1])
    return SimpleNamespace(
        token=body["token"], headers=bearer(body["token"]), id=account["id"], account=account, email=account["email"]
    )


def wait_until(condition, seconds: float = 5.0) -> None:
    """Wait for something the relay does in its own time, and fail when it does not come.

    The relay works on another thread than the test, so the test can only look again and again until the state it wants
    is there. `test_email.py` waits this way until enough password hashes are under way, `test_account_routes.py` until
    the last task of a deletion has ended. A fixed pause would be too short on one machine and a waste of time on
    another.

    Args:
        condition (Callable[[], bool]): Asked every 10 ms.
        seconds (float): How long to wait.
    """
    deadline = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < deadline, "never happened"
        time.sleep(0.01)


# --------------------------------------------------------------------------------------- the routes


def bearer(token: str) -> dict:
    """Write the Authorization header of a token.

    `signed_in` and `auth_headers` give their users ready headers with it, and `me`, `change_password` and
    `delete_account` build theirs from the token alone. In the relay `current_user` takes the header apart again. Nobody
    looks at the token here, so a forged one goes out just the same.

    Args:
        token (str): A user token, real or forged.

    Returns:
        dict: The header.
    """
    return {"Authorization": "Bearer " + token}


def signup_body(client, **changes) -> dict:
    """Write a sign-up that would succeed, with an invite of its own.

    It is for tests that send the sign-up themselves, because one field has to be wrong or the reply has to be a
    refusal. Where a test only needs an account, `signup` does it all. No request is sent here, but a new code is in the
    database when this returns, even if the caller puts another one in its place. The same body can go out twice, first
    with a mistake in it and then as it was.

    Args:
        client (TestClient): The relay, in process.
        **changes (str): Fields to replace.

    Returns:
        dict: The JSON body of route 4.
    """
    return {
        "email": new_email(),
        "password": new_password(),
        "name": "Ada Lovelace",
        "invite_code": invite(client),
        **changes,
    }


def signup(client, *, email=None, password=None, name="Ada Lovelace") -> SimpleNamespace:
    """Create an account with an email and a password.

    Most account tests begin with this call. It is a real sign-up: the route checks the form, hashes the password on one
    of its hash threads and writes the row, and `signed_in` looks the reply over. The user comes back signed in, so the
    test goes on at once with `user.headers`, and with `user.password` where the relay asks for the password again.

    Args:
        client (TestClient): The relay, in process.
        email (str | None): Its address, None for a new one.
        password (str | None): Its password, None for a new one.
        name (str): Its display name.

    Returns:
        SimpleNamespace: The user as `signed_in` gives it, and its `password`.
    """
    email, password = email or new_email(), password or new_password()
    response = client.post(
        "/v1/auth/email/signup",
        json={"email": email, "password": password, "name": name, "invite_code": invite(client)},
    )
    user = signed_in(response, 201, created=True)
    user.password = password
    return user


def login(client, email: str, password: str, **kwargs):
    """Log in with an email and a password, right or wrong.

    Tests use it to find out which password opens the account now, and whether a change has ended the earlier tokens:
    every login gives out the same token until the version that is signed into it moves. In the relay `email_login`
    counts the try for this email before it checks the password, so guesses sent side by side cannot outrun the limit.

    Args:
        client (TestClient): The relay, in process.
        email (str): The address, spelled in any way.
        password (str): The password to try.
        **kwargs (dict): More for the request, such as `headers`.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post("/v1/auth/email/login", json={"email": email, "password": password}, **kwargs)


def reset(client, email: str, code: str, password: str):
    """Set a new password with a reset code.

    The code was made before, by `stored_code` or by the command line. In the relay `email_reset` looks for it, hashes
    the new password, and hands both to `store.accounts.reset_password`, which does the rest in one transaction. The
    test checks the reply with `signed_in` or `refused`, and often tries the old token and the old password next.

    Args:
        client (TestClient): The relay, in process.
        email (str): The account's address.
        code (str): The code from the Mac.
        password (str): The new password.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(RESET, json={"email": email, "code": code, "password": password})


def me(client, token: str):
    """Ask the relay whose token this is.

    Tests call it after nearly every change, since the reply answers two questions at once: does the relay still take
    this token, and what does the account look like now? The token check remembers a user's row for up to 30 seconds. A
    call before the change fills that memory, and a call after it shows whether the memory was dropped in time.

    Args:
        client (TestClient): The relay, in process.
        token (str): A user token, live or dead.

    Returns:
        httpx.Response: The Account, or the token check's 401.
    """
    return client.get("/v1/me", headers=bearer(token))


def change_password(client, token: str, current: str, new: str):
    """Replace a password from inside the account.

    The route in `me.py` asks for the current password even though the token is good, and a wrong one counts as a guess
    against this user. The routes that delete the account and that add a passkey share that count. After a success only
    the token in the reply still works, so the test goes on with that one.

    Args:
        client (TestClient): The relay, in process.
        token (str): The user's token.
        current (str): The password the account has now, or a wrong guess.
        new (str): The one to set.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(PASSWORD, headers=bearer(token), json={"current_password": current, "new_password": new})


def delete_account(client, token: str, password: str | None):
    """Delete the account a token belongs to.

    The relay deletes the rows first and the photos next, then answers with an empty 204. A second sweep of the photos
    follows behind the reply, as a task of its own: `waiting_sweeps` tells a test whether it is still to come. Other
    tests only need what a deletion leaves behind: a token without a user, or an address that is free again.

    Args:
        client (TestClient): The relay, in process.
        token (str): The user's token.
        password (str | None): Its current password, None to give none.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(DELETE, headers=bearer(token), json={"current_password": password})


def app_code(client, headers: dict, challenge=DROP) -> dict:
    """Get a one-time code that signs the app in as this user.

    This is the first half of a sign-in on the phone, and `exchange` is the second. Without a challenge it plays the
    page that shows the QR code, with one the sign-in sheet of the app. The relay stores only the hash of the code, so
    this reply is the one place where the code itself can be read. It goes to `secret`, because as long as it lives it
    stands for a sign-in.

    Args:
        client (TestClient): The relay, in process.
        headers (dict): The user's Authorization header.
        challenge (str | None): A PKCE challenge, or null. Left out: the request has no body.

    Returns:
        dict: `code` and `expires_in`, and without a challenge the `link` and `qr_svg` of the page.
    """
    made = client.post(APP_CODE, headers=headers, json=None if challenge is DROP else {"challenge": challenge})
    assert made.status_code == 201 and made.headers["cache-control"] == "no-store", made.text
    secret(made.json()["code"])
    return made.json()


def exchange(client, code: str, verifier=DROP):
    """Trade a one-time code for a token, as the app does.

    `app_code` has made the code before. The route uses the code up first and only then checks the verifier, the secret
    that the app kept for itself, so even a try with the wrong one ends the code. One test has two threads call this at
    the same moment, and only one of them may get in.

    Args:
        client (TestClient): The relay, in process.
        code (str): The code from the QR code or from the sign-in sheet.
        verifier (str | None): The PKCE verifier, or null. Left out: the field is not sent.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(EXCHANGE, json={"code": code} | ({} if verifier is DROP else {"verifier": verifier}))


# ------------------------------------------------------------------ what a user leaves on the relay


def life(client, headers: dict) -> SimpleNamespace:
    """Use the relay as a user does: a session, an answered ask with its photo, a question, an attempt.

    Tests call this first when there has to be something to lose or to find: before a deletion, or before another user
    tries to look. It takes the routes in the order of a user: open a session, ask, read the history, practise. The fake
    model answers, but the photo really goes to the test bucket, and is read back once before the test goes on.
    `rows_left` and `photo_exists` then tell what is still there.

    Args:
        client (TestClient): The relay, in process.
        headers (dict): The user's Authorization header.

    Returns:
        SimpleNamespace: The ids `session`, `ask` and `question`, and `photo`, its key in the photo store.
    """
    session_id = new_session(client, headers)
    done = events(ask(client, headers, session_id))[-1][1]
    assert done["status"] == "answered"
    question_id = client.get(f"/v1/sessions/{session_id}", headers=headers).json()["asks"][0]["questions"][0]["id"]
    assert (
        client.post(
            "/v1/practice/attempts", headers=headers, json={"question_id": question_id, "given": "A"}
        ).status_code
        == 200
    )
    photo = one(client, "select images from asks where id = %s", (done["ask_id"],))["images"][0]["key"]
    assert run(client, photos.get_image, photo) == JPEG
    return SimpleNamespace(session=session_id, ask=done["ask_id"], question=question_id, photo=photo)


def rows_left(client, user_id: str, left: SimpleNamespace) -> dict:
    """Count what is still there of a user and of what `life` made for it.

    Called before a deletion it proves that `life` has left one row in each table, and after it that none is left. Each
    row is looked up by its own id and not through the user, so a row that lost its owner would still be counted. The
    photo is not in the database: `photo_exists` looks for that.

    Args:
        client (TestClient): The relay, in process.
        user_id (str): The user's id.
        left (SimpleNamespace): What `life` returned.

    Returns:
        dict: Rows by table: 1 in each while the account lives, 0 once it is deleted.
    """
    return one(
        client,
        """
        select (select count(*) from users where id = %(user)s) as users,
               (select count(*) from sessions where id = %(session)s) as sessions,
               (select count(*) from asks where id = %(ask)s) as asks,
               (select count(*) from llm_calls where ask_id = %(ask)s) as llm_calls,
               (select count(*) from questions where id = %(question)s) as questions,
               (select count(*) from attempts where question_id = %(question)s) as attempts""",
        {"user": user_id, "session": left.session, "ask": left.ask, "question": left.question},
    )


def photo_exists(client, key: str) -> bool:
    """Look for a photo in the photo store.

    It goes together with `rows_left`: that one counts the rows, this one asks for the photo that `life` has uploaded.
    Photos lie in a store outside the database, so no deleted row takes them along, and the relay has to delete them
    itself with `photos.delete_photos`. The question runs on the relay's event loop, which gives the download to a
    thread.

    Args:
        client (TestClient): The relay, in process.
        key (str): Its key.

    Returns:
        bool: Whether it is there, unchanged. False for any error of the store too, not only for a missing key.
    """
    try:
        return run(client, photos.get_image, key) == JPEG
    except Exception:  # botocore's NoSuchKey
        return False
