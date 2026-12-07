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
import pytest

from test_contract import (  # helpers only: the tests of that module stay there
    JPEG, ONLY_FOR_THE_RELAY, RELAY_ENV, ROOT, RUST_RELAY, _free_port, _schema, ask, db, events, model_calls,
    new_session, start_pair, start_relay, stop_relay, token,
)

pytestmark = pytest.mark.skipif(not RUST_RELAY.exists(), reason="relay-rs is not built: cd relay-rs && cargo build --release")


@pytest.fixture
def rust():
    _schema()
    relay = start_relay("rust")
    yield relay
    stop_relay(relay)


def log_line(relay, needle: str) -> str:
    for _ in range(50):
        for line in relay.log.read_text().splitlines():
            if needle in line:
                return line
        time.sleep(0.05)
    raise AssertionError(f"no log line with {needle!r}")


def test_no_database_round_trip_before_the_model_call(rust):
    headers = token("rs-alice")
    session_id = new_session(rust, headers)  # created through the relay: it is in memory
    done = events(ask(rust, headers, session_id))[-1][1]
    assert "db_before_model=0" in log_line(rust, f"ask={done['ask_id']}")

    # A session the relay has never seen costs one lookup, once.
    (user_id,), = db("select id from users where name = 'rs-alice'")
    (foreign,), = db("insert into sessions (user_id, device_label) values (%s, 'made elsewhere') returning id", (user_id,))
    first = events(ask(rust, headers, str(foreign)))[-1][1]
    second = events(ask(rust, headers, str(foreign)))[-1][1]
    assert "db_before_model=1" in log_line(rust, f"ask={first['ask_id']}")
    assert "db_before_model=0" in log_line(rust, f"ask={second['ask_id']}")

    # The log line carries ids, model, status and timings: nothing from the ask itself.
    line = log_line(rust, f"ask={done['ask_id']}")
    assert re.fullmatch(
        r"ask user=rs-alice ask=[0-9a-f-]{36} deadline=10s model=fake status=answered ttfa_ms=\d+ total_ms=\d+ "
        r"overhead_ms=\d+ pre_model_us=\d+ db_before_model=0", line), line


def test_a_second_relay_on_the_same_database_refuses_to_start(rust):
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, "PORT": str(_free_port())}
    second = subprocess.run([str(RUST_RELAY)], cwd=ROOT, env=env, capture_output=True, timeout=20)
    assert second.returncode == 1
    assert b"another relay is already writing asks to this database" in second.stderr
    assert httpx.get(f"{rust.base}/healthz").status_code == 200  # the first one is untouched


def test_a_killed_relay_resumes_the_ask_under_the_same_id():
    _schema()
    first = start_relay("rust")
    try:
        headers = token("rs-alice")
        session_id = new_session(first, headers)
        key = uuid.uuid4()
        broken = []

        def first_attempt():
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


def test_startup_loads_a_hundred_thousand_keys_in_under_a_second():
    _schema()
    (user_id,), = db("insert into users (name) values ('rs-bulk') on conflict (name) do update set revoked_at = null returning id")
    (session_id,), = db("insert into sessions (user_id, device_label) values (%s, 'bulk') returning id", (user_id,))
    try:
        db("insert into asks (id, session_id, client_id, deadline_s, status) "
           "select gen_random_uuid(), %s, gen_random_uuid(), 10, 'answered' from generate_series(1, 100000) returning 1", (session_id,))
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
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, **extra, "PORT": str(_free_port())}
    run = subprocess.run([str(RUST_RELAY)], cwd=ROOT, env=env, capture_output=True, timeout=20)
    assert run.returncode == 1
    return run.stderr.decode()


def test_everything_but_the_ask_path_is_answered_by_the_python_relay():
    _schema()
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
        assert page.status_code == 200 and page.text == (ROOT / "relay" / "app" / "web" / "index.html").read_text()
        listed = httpx.get(f"{rust.base}/v1/sessions", headers=headers)  # the same path as POST, another method
        assert listed.status_code == 200 and session_id in {row["id"] for row in listed.json()}
        recent = httpx.get(f"{rust.base}/v1/questions", headers=headers)
        assert question["id"] in {row["id"] for row in recent.json()}
        image = httpx.get(f"{rust.base}/v1/questions/{question['id']}/image", headers=headers)
        assert image.status_code == 200 and image.content == JPEG and image.headers["content-type"] == "image/jpeg"
        practice = httpx.get(f"{rust.base}/v1/practice/next", headers=headers, params={"lang": "any", "kind": "any"})
        assert practice.status_code == 200 and practice.json()["question"]["id"]
        attempt = httpx.post(f"{rust.base}/v1/practice/attempts", headers=headers,
                             json={"question_id": question["id"], "given": question["answer"]})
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
    _schema()
    rust = start_pair({"LLM_PROVIDER": "openai", "LLM_MODEL": "some-model"})  # the Python relay behind keeps the fake model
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
    assert "ASKS_VIA must be rust or python" in refused_to_start({"ASKS_VIA": "sideways"})
    assert "needs ANTHROPIC_API_KEY" in refused_to_start({"LLM_PROVIDER": "anthropic"})
    assert "LLM_STRUCTURED must be schema or prompt" in refused_to_start({"LLM_STRUCTURED": "maybe"})
