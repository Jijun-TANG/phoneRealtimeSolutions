"""Process-level tests of the Rust relay: what the contract suite cannot see.

No database round trip before the model call, one writer enforced by a lock, every key loaded at
startup, an ask that survives `kill -9`, and the two relays working as one: Rust in front, the
Python relay behind it. Skipped until `cargo build --release` has run.
"""

import os
import re
import subprocess
import threading
import time
import uuid

import httpx
import psycopg
import pytest

from app import config, signin
from harness import (
    JPEG,
    ONLY_FOR_THE_RELAY,
    RELAY_ENV,
    ROOT,
    RUST_RELAY,
    ask,
    db,
    ensure_schema,
    events,
    free_port,
    model_calls,
    new_session,
    start_pair,
    start_relay,
    stop_relay,
    token,
)

pytestmark = pytest.mark.skipif(
    not RUST_RELAY.exists(), reason="relay-rs is not built: cd relay-rs && cargo build --release"
)


@pytest.fixture
def rust():
    """The Rust relay, alone, on a database that has its tables.

    The tests that need one relay and never stop it take this; those that kill or restart one start it themselves. Each
    test gets a new process, so the relay's memory holds only what `load_memory` has just read from the database. No
    Python relay is started with it, so these tests keep to the routes that Rust answers itself. `stop_relay` at the end
    also frees the writer lock, which allows one Rust relay per database: without that the relay of the next test could
    not start.

    Yields:
        Relay: Running for one test.
    """
    ensure_schema()
    relay = start_relay("rust")
    yield relay
    stop_relay(relay)


def log_line(relay, needle: str) -> str:
    """Wait for a line of a relay's log: it can be written after the reply has arrived.

    Tests call this with the id of an ask, or with words from the lines that a relay prints at its start. The relay is
    another process and prints the line of an ask only after `done` has gone out, so a test that has just read the reply
    may look too early. What it is after is something that only the log tells, such as how many queries the ask has
    waited for.

    Args:
        relay (Relay): The relay.
        needle (str): A part of the line.

    Returns:
        str: The first line that holds it.

    Raises:
        AssertionError: It did not come in 50 looks, 0.05 s apart.
    """
    for _ in range(50):
        for line in relay.log.read_text().splitlines():
            if needle in line:
                return line
        time.sleep(0.05)
    raise AssertionError(f"no log line with {needle!r}")


def test_no_database_round_trip_before_the_model_call(rust):
    """An ask in a known session waits for no query before its model call.

    Its log line has the proof, with the stages that add up to all the time spent before the call.

    Opening the session through the relay has put both the session and the user into its memory, so `create_ask` finds
    all it needs there. For the second part `db` writes a session behind the relay's back: `decide` looks it up once and
    then knows it too. The stages come from the `Stopwatch` that an ask carries from `create_ask` into `run_ask`, and
    their sum is held against the total that the relay prints. A query that crept in before the model call would take
    its time from the deadline of every ask.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    headers = token("rs-alice")
    session_id = new_session(rust, headers)  # created through the relay: it is in memory
    done = events(ask(rust, headers, session_id))[-1][1]
    assert "db_before_model=0" in log_line(rust, f"ask={done['ask_id']}")

    # A session the relay has never seen costs one lookup, once.
    ((user_id,),) = db("select id from users where name = 'rs-alice'")
    ((foreign,),) = db(
        "insert into sessions (user_id, device_label) values (%s, 'made elsewhere') returning id", (user_id,)
    )
    first = events(ask(rust, headers, str(foreign)))[-1][1]
    second = events(ask(rust, headers, str(foreign)))[-1][1]
    assert "db_before_model=1" in log_line(rust, f"ask={first['ask_id']}")
    assert "db_before_model=0" in log_line(rust, f"ask={second['ask_id']}")

    # The log line carries ids, model, status and timings: nothing from the ask itself.
    line = log_line(rust, f"ask={done['ask_id']}")
    match = re.fullmatch(
        r"ask user=rs-alice ask=[0-9a-f-]{36} deadline=10s model=fake status=answered ttfa_ms=\d+ total_ms=\d+ "
        r"overhead_ms=\d+ pre_model_us=(\d+) db_before_model=0 stages=(\S+)",
        line,
    )
    assert match, line

    # The stages, in microseconds, in the order they ran. Those before the model call add up to
    # pre_model_us: no part of it is unaccounted for (each stage is cut to a whole microsecond).
    stages = [(name, int(us)) for name, us in (stage.split(":") for stage in match[2].split(","))]
    assert [name for name, _ in stages] == ["body", "auth", "form", "decide", "start", "answer", "review", "store"]
    assert 0 <= int(match[1]) - sum(us for _, us in stages[:5]) <= 5, line
    assert dict(stages)["answer"] >= 60_000  # the fake model's delay is the model's, not the relay's
    # Against another clock: total_ms runs from the handler's start to the end of the model's reply.
    # A stage counted twice would add the 60 ms of `answer` again.
    assert abs(sum(us for _, us in stages[1:7]) / 1000 - done["total_ms"]) < 30, line


def test_a_second_relay_on_the_same_database_refuses_to_start(rust):
    """The lock keeps one writer per database: a second relay exits, and says why.

    The relay of the `rust` fixture is running and holds the writer lock. The second one is not started with
    `start_relay`, because its end is what the test waits for. It gets as far as `become_only_writer`, where Postgres
    refuses it the lock. Each relay answers from its own memory of the keys, so with two of them the same ask could be
    run and paid twice.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, "PORT": str(free_port())}
    second = subprocess.run([str(RUST_RELAY)], cwd=ROOT, env=env, capture_output=True, timeout=20)
    assert second.returncode == 1
    assert b"another relay is already writing asks to this database" in second.stderr
    assert httpx.get(f"{rust.base}/healthz").status_code == 200  # the first one is untouched


def test_a_killed_relay_resumes_the_ask_under_the_same_id():
    """The pending row survives `kill -9`: the phone's retry finishes that ask, and does not start another.

    The test starts its relays itself, because it has to kill one. `first_attempt` sends the ask on a thread, while the
    test watches the database until the row of the ask is there, still marked as pending: `spawn_pending_row` writes it
    beside the model call. The kill frees the writer lock, so a second relay can start, and `load_memory` learns from
    that row that the key belongs to an ask which is not finished. The phone's retry then runs it to its end, and one
    more request gets a replay, the stored result sent again. Without the row the answer would come under another id
    than the one the phone was given first.
    """
    ensure_schema()
    first = start_relay("rust")
    try:
        headers = token("rs-alice")
        session_id = new_session(first, headers)
        key = uuid.uuid4()
        broken = []

        def first_attempt():
            """Send the ask that will be cut. Keep the text that came, or the error.

            It runs on a thread because `ask` only comes back when the stream is over, and the test has to kill the
            relay before that. The note makes the model take three seconds, which is time enough to find the pending
            row. When the thread has ended, the test looks into `broken` and must not find a `done` there.
            """
            try:
                broken.append(ask(first, headers, session_id, key=key, note="fake:ttfa=3").text)
            except httpx.HTTPError as error:
                broken.append(error)

        thread = threading.Thread(target=first_attempt)
        thread.start()
        rows = []
        for _ in range(60):  # the pending row is written beside the model call
            rows = db("select id, status from asks where client_id = %s", (key,))
            if rows:
                break
            time.sleep(0.05)
        assert rows and rows[0][1] == "pending"
        first.process.kill()  # kill -9 in the middle of the ask
        first.process.wait(5)
        thread.join(10)
        assert not (isinstance(broken[0], str) and "event: done" in broken[0])  # the phone never got a result
    finally:
        stop_relay(first)

    second = start_relay("rust")  # takes the lock the dead relay held, and loads the pending row
    try:
        got = events(ask(second, headers, session_id, key=key))  # the phone's retry, same key
        assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
        assert got[-1][1]["ask_id"] == str(rows[0][0]) and got[-1][1]["status"] == "answered"
        assert db("select id, status from asks where client_id = %s", (key,)) == [(rows[0][0], "answered")]
        assert model_calls(got[-1][1]["ask_id"]) == ["ok"]  # the killed attempt never got to write its row
        again = events(ask(second, headers, session_id, key=key))
        assert again[-1][1]["ask_id"] == str(rows[0][0]) and model_calls(again[-1][1]["ask_id"]) == ["ok"]
    finally:
        stop_relay(second)


def test_a_failed_ask_is_asked_again_after_a_restart_and_after_a_kill():
    """What memory knows of a failed ask comes back from the database: not settled, its id, its owner.

    The second run is cut by `kill -9`: the third one still finishes the same ask.

    Three relays follow one another on the same database, and each knows the ask only from what the one before has
    stored. The first leaves it failed. The second turns Bob away, because `load_keys` reads the owner of each key as
    well, and is then killed while `swallowed` waits for Alice's answer on a thread. The third has only a pending row to
    go by. A relay that forgot unfinished keys at its start would give the ask a new id, and would let Bob take the key
    over.
    """
    ensure_schema()
    relay = start_relay("rust")
    try:
        alice, bob = token("rs-alice"), token("rs-bob")
        session_id, key = new_session(relay, alice), uuid.uuid4()
        ask_id = events(ask(relay, alice, session_id, key=key, note="fake:fail"))[-1][1]["ask_id"]
        stop_relay(relay)

        relay = start_relay("rust")
        assert ask(relay, bob, new_session(relay, bob), key=key).status_code == 409
        cut = threading.Thread(target=swallowed, args=(relay, alice, session_id, key))
        cut.start()
        for _ in range(60):
            if db("select status from asks where client_id = %s", (key,)) == [("pending",)]:
                break
            time.sleep(0.05)
        relay.process.kill()  # kill -9 in the middle of the second run
        relay.process.wait(5)
        cut.join(10)
        assert db("select id::text, status from asks where client_id = %s", (key,)) == [(ask_id, "pending")]

        relay = start_relay("rust")
        done = events(ask(relay, alice, session_id, key=key))[-1][1]
        assert done["status"] == "answered" and done["ask_id"] == ask_id
        assert sorted(model_calls(ask_id)) == ["error", "ok"]  # the killed run never got to write its row
    finally:
        stop_relay(relay)


def test_a_settled_ask_is_replayed_after_a_restart():
    """An ask that ended answered, late or refused is settled for the next relay too: no second model call.

    The first relay answers one ask for each status. The rows are changed between the two relays, while none is running:
    a running one would not notice, since it answers from memory. The second relay reads each key with its status in
    `load_keys`, and `decide` then has `replay` send the stored result, whichever of the three it is. `model_calls`
    still shows only the call of the first relay. A status forgotten in that query would make people pay again for an
    ask that is over.
    """
    ensure_schema()
    relay = start_relay("rust")
    try:
        headers = token("rs-alice")
        session_id = new_session(relay, headers)
        keys = {status: uuid.uuid4() for status in ("answered", "late", "refused")}
        for key in keys.values():
            assert events(ask(relay, headers, session_id, key=key))[-1][1]["status"] == "answered"
        stop_relay(relay)
        for status, key in keys.items():  # the fake model never refuses, and is late only after 5 s
            db("update asks set status = %s where client_id = %s returning 1", (status, key))

        relay = start_relay("rust")
        for status, key in keys.items():
            done = events(ask(relay, headers, session_id, key=key))[-1][1]
            assert done["status"] == status and model_calls(done["ask_id"]) == ["ok"]
    finally:
        stop_relay(relay)


def swallowed(relay, headers, session_id, key) -> None:
    """Send an ask that will be cut after its row is written, and ignore how it ends.

    `test_a_failed_ask_is_asked_again_after_a_restart_and_after_a_kill` runs this on a thread and kills the relay as
    soon as the pending row is there. The connection then breaks in the middle of the stream and `ask` raises, which is
    expected and would only fill the output of the tests. What became of the ask is read from the database.

    Args:
        relay (Relay): The relay, killed meanwhile.
        headers (dict): The Authorization header.
        session_id (str): The session the ask belongs to.
        key (uuid.UUID): The Idempotency-Key.
    """
    try:
        ask(relay, headers, session_id, key=key, note="fake:ttfa=3")
    except httpx.HTTPError:
        pass


def test_a_run_that_cannot_write_its_row_keeps_its_key(rust):
    """The key of an ask stays its owner's, with its id, when the database refuses the row of its next run.

    The first run fails and leaves its row, and the test then locks that row from a connection of its own. The next run
    calls the model and answers, but `spawn_pending_row` waits for the locked row until the relay's five seconds for a
    statement are over, so `done` has to say that nothing was stored. In the relay's memory the key must still be
    Alice's, under the same id and free for another run. Bob's 409 shows whose it is, and her last request shows the
    rest: by then the lock is gone and the result is stored.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    alice, bob = token("rs-alice"), token("rs-bob")
    session_id, key = new_session(rust, alice), uuid.uuid4()
    ask_id = events(ask(rust, alice, session_id, key=key, note="fake:fail"))[-1][1]["ask_id"]
    with psycopg.connect(config.DATABASE_URL) as holding:  # the relay gives a statement 5 s, then it fails
        holding.execute("select 1 from asks where client_id = %s for update", (key,))
        done = events(ask(rust, alice, session_id, key=key))[-1][1]
    assert done["ask_id"] == ask_id and done["issues"] == ["the relay could not store this result"]
    assert ask(rust, bob, new_session(rust, bob), key=key).status_code == 409
    done = events(ask(rust, alice, session_id, key=key))[-1][1]
    assert done["ask_id"] == ask_id and done["status"] == "answered" and done["issues"] == []
    assert sorted(model_calls(ask_id)) == ["error", "ok"]


def test_the_key_of_a_deleted_ask_can_be_used_again(rust):
    """app.purge deletes rows behind this relay: the key then stands for nothing, and is not refused for ever.

    The session is deleted with `db` while the relay runs, so its memory still says that the ask is settled, which means
    that its result is final. The first request therefore starts `replay`, which finds no row, says so in `done` and
    makes the relay forget both the key and the session. The second one then looks the session up and gets a 404, and
    the third, in a new session, is answered like any new ask. If the relay did not forget, the key would lead into the
    same dead end until the next restart.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    headers = token("rs-alice")
    session_id, key = new_session(rust, headers), uuid.uuid4()
    assert events(ask(rust, headers, session_id, key=key))[-1][1]["status"] == "answered"
    db("delete from sessions where id = %s returning 1", (session_id,))
    gone = events(ask(rust, headers, session_id, key=key))
    assert gone == [
        ("done", {"status": "failed", "issues": ["the stored result could not be read"], "photos_stored": False})
    ]
    assert ask(rust, headers, session_id, key=key).status_code == 404  # as the Python relay says it
    assert events(ask(rust, headers, new_session(rust, headers), key=key))[-1][1]["status"] == "answered"


def test_startup_loads_a_hundred_thousand_keys_in_under_a_second():
    """Every Idempotency-Key is loaded before the first request: many of them must not delay the start.

    One statement of `db` fills the table before the relay starts. `load_memory` reads all of it between taking the
    writer lock and opening the port, and prints how long that took, which is the line the test reads with `log_line`.
    Until then no phone gets an answer, and that is why the time has a limit. The rows go again at the end, even after a
    failure: every later relay on this database would have to load them.
    """
    ensure_schema()
    ((user_id,),) = db(
        "insert into users (name) values ('rs-bulk') on conflict (name) do update set revoked_at = null returning id"
    )
    ((session_id,),) = db("insert into sessions (user_id, device_label) values (%s, 'bulk') returning id", (user_id,))
    try:
        db(
            "insert into asks (id, session_id, client_id, deadline_s, status) "
            "select gen_random_uuid(), %s, gen_random_uuid(), 10, 'answered' from generate_series(1, 100000) returning 1",
            (session_id,),
        )
        relay = start_relay("rust")
        try:
            line = log_line(relay, "single-writer lock held")
            asks, millis = (int(n) for n in re.search(r"(\d+) asks and \d+ sessions loaded in (\d+) ms", line).groups())
            assert asks >= 100_000 and millis < 1000, line
        finally:
            stop_relay(relay)
    finally:
        db("delete from sessions where id = %s returning 1", (session_id,))  # the asks go with it


# ------------------------------------------------------------- Rust in front, Python behind


def refused_to_start(extra: dict) -> str:
    """Start the Rust relay with a configuration it must refuse.

    `test_the_relay_refuses_a_configuration_that_cannot_work` calls this for each wrong setting. It waits for the
    program to end, where `start_relay` would wait for an answer on `/healthz`. The relay checks its settings before it
    touches the database or the writer lock, so it does not matter whether another one is running.

    Args:
        extra (dict): Environment variables on top of those of every test.

    Returns:
        str: What it printed on stderr before it exited.
    """
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, **extra, "PORT": str(free_port())}
    run = subprocess.run([str(RUST_RELAY)], cwd=ROOT, env=env, capture_output=True, timeout=20)
    assert run.returncode == 1
    return run.stderr.decode()


def test_everything_but_the_ask_path_is_answered_by_the_python_relay():
    """One address, two relays: Rust answers the ask path, Python every other route.

    Python also embeds the questions Rust stored. When it is gone, asks go on and the rest is a 502 that names it.

    `start_pair` starts the two relays as in service, except that `embed_missing` in the Python one looks for new
    questions every 0.2 seconds instead of every 30. All requests go to the Rust relay, and the logs tell who has done
    the work: the ask appears in the front one only. The other routes come back through `proxy`, one of each subject:
    the page, the history, the photo, practice and search. Then the test stops the relay behind, while the front one
    goes on. An ask needs nothing from the stopped one, and for everything else `proxy` finds nobody there any more.
    """
    ensure_schema()
    rust = start_pair(python_extra={"EMBED_EVERY_S": "0.2"})
    try:
        headers = token("rs-alice")
        session_id = new_session(rust, headers)
        got = events(ask(rust, headers, session_id))
        done, question = got[-1][1], got[2][1]["questions"][0]
        assert "db_before_model=0" in log_line(rust, f"ask={done['ask_id']}")  # the ask was answered in Rust
        assert done["ask_id"] not in rust.behind.log.read_text()  # and never reached Python

        # Python's routes, reached through the Rust relay.
        page = httpx.get(f"{rust.base}/")
        assert page.status_code == 200 and page.text == (ROOT / "relay-py" / "app" / "web" / "index.html").read_text()
        listed = httpx.get(f"{rust.base}/v1/sessions", headers=headers)  # the same path as POST, another method
        assert listed.status_code == 200 and session_id in {row["id"] for row in listed.json()}
        recent = httpx.get(f"{rust.base}/v1/questions", headers=headers)
        assert question["id"] in {row["id"] for row in recent.json()}
        image = httpx.get(f"{rust.base}/v1/questions/{question['id']}/image", headers=headers)
        assert image.status_code == 200 and image.content == JPEG and image.headers["content-type"] == "image/jpeg"
        practice = httpx.get(f"{rust.base}/v1/practice/next", headers=headers, params={"lang": "any", "kind": "any"})
        assert practice.status_code == 200 and practice.json()["question"]["id"]
        attempt = httpx.post(
            f"{rust.base}/v1/practice/attempts",
            headers=headers,
            json={"question_id": question["id"], "given": question["answer"]},
        )
        assert attempt.status_code == 200 and attempt.json()["correct"] is True  # a JSON body goes through
        assert httpx.get(f"{rust.base}/v1/questions").status_code == 401  # auth still fails closed, in Python
        assert httpx.get(f"{rust.base}/v1/nothing-here", headers=headers).status_code == 404

        # The Rust relay has no embedder: the Python relay picks up the questions it stored.
        for _ in range(100):
            found = httpx.get(f"{rust.base}/v1/search", headers=headers, params={"q": question["question_text"]}).json()
            if any(hit["id"] == question["id"] for hit in found):
                break
            time.sleep(0.1)
        else:
            raise AssertionError("the question stored by the Rust relay was never embedded")

        # Without the Python relay the ask path still answers. The rest says what is missing.
        behind, rust.behind = rust.behind, None
        stop_relay(behind)
        missing = httpx.get(f"{rust.base}/v1/questions", headers=headers)
        assert missing.status_code == 502 and "Python relay" in missing.json()["detail"]
        assert events(ask(rust, headers, session_id))[-1][1]["status"] == "answered"
    finally:
        stop_relay(rust)


def test_asks_go_to_the_python_relay_for_a_provider_without_a_rust_client():
    """With a provider only Python can call, the Rust relay passes the asks on too, and says so at startup.

    Only the relay in front is told to use `openai`; the one behind keeps the fake model, so the answer costs nothing.
    In the Rust relay `native_asks` is false for this provider, and `router` then passes every request to `proxy`. The
    line of the ask stands in Python's log and not in the other. If the Rust relay took such an ask itself, its
    `stream_answer` would fall back to the fake model and send an invented answer.
    """
    ensure_schema()
    # the Python relay behind keeps the fake model
    rust = start_pair({"LLM_PROVIDER": "openai", "LLM_MODEL": "some-model"})
    try:
        assert "asks=passed to the Python relay (no Rust client for openai)" in log_line(rust, "ready on")
        headers = token("rs-alice")
        done = events(ask(rust, headers, new_session(rust, headers)))[-1][1]
        assert done["status"] == "answered" and model_calls(done["ask_id"]) == ["ok"]
        assert f"ask={done['ask_id']}" in log_line(rust.behind, f"ask={done['ask_id']}")  # answered by Python
        assert "ask user=" not in rust.log.read_text()
    finally:
        stop_relay(rust)


def test_the_relay_refuses_a_configuration_that_cannot_work():
    """A setting that cannot work stops the relay at startup, with a sentence that names the variable.

    Each case is one wrong setting on top of those that work, given to `refused_to_start`. `Config.check` finds the
    mistake, and `main` prints its sentence and stops before anything is opened. So a typing error in `.env` is seen by
    whoever starts the relay, and not by the first person who asks a question.
    """
    assert "ASKS_VIA must be rust or python" in refused_to_start({"ASKS_VIA": "sideways"})
    assert "needs ANTHROPIC_API_KEY" in refused_to_start({"LLM_PROVIDER": "anthropic"})
    assert "LLM_STRUCTURED must be schema or prompt" in refused_to_start({"LLM_STRUCTURED": "maybe"})


# ---------------------------------------------- a new token works at once (BUILD_PLAN §6.5)
# What a password change, a reset or "sign out everywhere" does on the Python relay is, for this
# relay, one `token_version` bump in the row it caches.


def bumped(name: str) -> dict:
    """The token the Python relay hands out after a password change, a reset or a rotation.

    `token` has made the user before, and the relay under test already has the row in its memory. The new version goes
    straight into the database with `db`, just as the Python relay would write it, and nobody tells the Rust relay. What
    it then does with the new token and with the old one is what the tests look at.

    Args:
        name (str): The user's name.

    Returns:
        dict: The Authorization header to send.
    """
    ((user_id, version),) = db(
        "update users set token_version = token_version + 1 where name = %s returning id, token_version", (name,)
    )
    return {"Authorization": "Bearer " + config.make_token(user_id, version)}


def warm(relay, headers: dict) -> int:
    """Call POST /v1/warm: a route the Rust relay answers itself, and which checks the token.

    The tests of changed and refused tokens use this as the smallest request that needs a token: no session, no ask, and
    nothing to warm with the fake model. The status comes from `current_user` in `auth.rs`. It trusts the user's row in
    its memory, and looks at the database only when it has no fresh one or when that row refuses the token. A 204 also
    has the relay read the row again, for the ask that may follow.

    Args:
        relay (Relay): The relay.
        headers (dict): The Authorization header.

    Returns:
        int: The status: 204, or 401 for a refused token.
    """
    return httpx.post(f"{relay.base}/v1/warm", headers=headers).status_code


def test_a_new_token_works_at_once_and_ends_the_old_one(rust):
    """The cached user row refuses the new token, so the relay reads the row again, once. The old token ends there.

    Opening the session has just put the user's row into the relay's memory, and `bumped` changes the version in the
    database behind it. The new token does not fit the row in memory, so `recheck` reads it again before the ask goes
    on. The log line of that ask shows the one query, that of the next ask shows none. Without the second look somebody
    who has changed their password would be locked out here for up to 30 seconds.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    old = token("rs-rotate")
    session_id = new_session(rust, old)  # this relay has just read the user row: its copy is milliseconds old
    new = bumped("rs-rotate")
    done = events(ask(rust, new, session_id))[-1][1]  # at once, on the route this relay answers itself
    assert done["status"] == "answered"
    assert "db_before_model=1" in log_line(rust, f"ask={done['ask_id']}")  # the one read that learned the new version
    assert ask(rust, old, session_id).status_code == 401  # the old token died the moment the new one was used here
    again = events(ask(rust, new, session_id))[-1][1]
    assert "db_before_model=0" in log_line(rust, f"ask={again['ask_id']}")  # one read, once: asks stay free of lookups


def test_a_refused_token_costs_one_read_a_second(rust):
    """A flood of forged tokens is no flood of queries. The price: a new token can wait for the next second.

    `warm` is called several times in a row, then once more after a pause. The forged token uses up the one read that
    `recheck` allows in a second, so the new token, which is good, has to wait for the next. The test cannot see the
    reads themselves: that a good token gets a 401 is its proof that none took place. Without the limit anybody could
    keep the database busy with made-up tokens.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    good = token("rs-flood")
    assert warm(rust, good) == 204
    value = good["Authorization"]
    # this second's read
    assert warm(rust, {"Authorization": value[:-4] + ("0000" if not value.endswith("0000") else "1111")}) == 401
    new = bumped("rs-flood")
    assert warm(rust, new) == 401  # the same second: the relay does not go back to the database, so it cannot know yet
    time.sleep(1.1)
    assert warm(rust, new) == 204  # the next second's read


def test_an_account_enabled_again_does_not_wait_for_the_cache(rust):
    """The relay keeps "disabled" for up to 30 seconds, yet the next request gets in: a refusal makes it read again.

    Both changes are written with `db`, from outside the relay like those of the command line, and nobody tells the
    relay. The first request puts the disabled row into the relay's memory. The second finds that row, is refused by it,
    and so makes `recheck` look at the database, where the account is enabled again. The other way round there is no
    such look: a row that accepts a token is trusted until it is 30 seconds old.

    Args:
        rust (Relay): The Rust relay, alone.
    """
    headers = token("rs-enable")
    db("update users set revoked_at = now() where name = 'rs-enable' returning 1")
    assert warm(rust, headers) == 401  # read and cached as disabled
    db("update users set revoked_at = null where name = 'rs-enable' returning 1")
    assert warm(rust, headers) == 204


def test_an_account_made_through_the_front_door_asks_and_its_rotated_token_works_at_once():
    """Sign up, ask and rotate the token through the Rust relay: the two relays agree on who is who.

    Afterwards neither log holds the email, the password, the code or a token.

    `start_pair` runs both relays, and the invite is stored as `app.account` would store it. Signing up and changing the
    token are routes of Python, opening a session and asking are routes of Rust, and the phone sees one address. The two
    agree because both compute the signature from the same secret and from the version in the same row. After the change
    the Rust relay still has the old row in memory and has to look again, in `recheck`. Both logs are searched at the
    end, since what was typed has passed through both.
    """
    ensure_schema()
    rust = start_pair()
    try:
        code, email, password = (
            signin.codes.new_code(),
            f"rs-{uuid.uuid4().hex[:12]}@example.com",
            "pw-" + uuid.uuid4().hex,
        )
        db(
            "insert into auth_codes (code_hash, kind, expires_at) values (%s, 'invite', now() + interval '1 hour') returning 1",
            (signin.codes.hash_code(signin.codes.normalize_code(code)),),
        )  # what `app.account invite` stores
        signed_up = httpx.post(
            f"{rust.base}/v1/auth/email/signup",  # an account route: passed to Python
            json={"email": email, "password": password, "name": "Rust Door", "invite_code": code},
        )
        assert signed_up.status_code == 201, signed_up.text
        old = {"Authorization": "Bearer " + signed_up.json()["token"]}
        session_id = new_session(rust, old)
        done = events(ask(rust, old, session_id))[-1][1]
        assert done["status"] == "answered"
        # answered in Rust, and logged without the email
        assert "ask user=acct-" in log_line(rust, f"ask={done['ask_id']}")
        assert done["ask_id"] not in rust.behind.log.read_text()

        rotated = httpx.post(f"{rust.base}/v1/me/tokens/rotate", headers=old)  # Python bumps the version
        assert rotated.status_code == 200, rotated.text
        new = {"Authorization": "Bearer " + rotated.json()["token"]}
        assert new != old
        created = httpx.post(f"{rust.base}/v1/sessions", headers=new, json={"device_label": "after rotate"})
        assert created.status_code == 201, created.text  # the NEW token at once, on a route Rust answers itself
        # and the old one is dead here
        assert httpx.post(f"{rust.base}/v1/sessions", headers=old, json={}).status_code == 401
        assert events(ask(rust, new, created.json()["session_id"]))[-1][1]["status"] == "answered"
        for log in (rust.log, rust.behind.log):  # neither relay writes what was typed or handed out
            text = log.read_text()
            for secret in (email, password, code, signed_up.json()["token"], rotated.json()["token"]):
                assert secret not in text
    finally:
        stop_relay(rust)
