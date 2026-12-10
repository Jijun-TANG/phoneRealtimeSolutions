"""Black-box contract tests: one suite, run three times.

Against the Python relay, against the Rust relay, and against the Rust relay as a pure proxy in
front of the Python one (ASKS_VIA=python, the way back). Each relay is started as a subprocess on
the test database with the fake model. The tests only use HTTP, then read Postgres and the photo
store: nothing here reaches into a relay's code.
Needs `docker compose up -d`. The Rust runs are skipped until `cargo build --release` has run.
"""
import asyncio
import json
import os
import socket
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path

RELAY_ENV = {
    "RELAY_SECRET": "test-secret-" + "x" * 32,
    "DATABASE_URL": "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay_test",
    "S3_BUCKET": "askrelay-test",
    "LLM_PROVIDER": "fake",
    "EMBED_MODEL": "fake",
    "LLM_WARM": "off",
    "PRACTICE_SCOPE": "own",
    # empty = "not set": keeps a developer's .env from leaking into the tests
    "LLM_MODEL": "", "LLM_BASE_URL": "", "LLM_STRUCTURED": "", "REPLY_LANGUAGE": "",
    "PROFILE_5": "", "PROFILE_10": "", "PROFILE_30": "", "PROFILE_60": "",
    "FAKE_TTFA_S": "", "FAKE_REVIEW_S": "",
}
os.environ.update(RELAY_ENV)  # the same values as test_api.py: this process only signs tokens and reads back

import httpx  # noqa: E402
import psycopg  # noqa: E402
import pytest  # noqa: E402

from app import config, store  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
RUST_RELAY = ROOT / "relay-rs" / "target" / "release" / "relay-rs"
ADMIN_DSN = "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay"
JPEG = b"\xff\xd8\xff\xe0" + b"askrelay-contract-image" * 8
# What only the relays under test get: a short grace so the hard cap is testable, a low size limit.
# Empty = "not set": a developer's .env decides neither the routing nor the provider of a test.
ONLY_FOR_THE_RELAY = {
    "REVIEW_GRACE_SECONDS": "1", "MAX_IMAGE_BYTES": "600000", "HOST": "127.0.0.1",
    "ASKS_VIA": "", "PYTHON_RELAY_URL": "", "EMBED_EVERY_S": "",
    "ANTHROPIC_API_KEY": "", "ANTHROPIC_AUTH_TOKEN": "", "ANTHROPIC_BASE_URL": "",
}


@dataclass
class Relay:
    kind: str  # python | rust
    base: str
    process: subprocess.Popen
    log: Path
    behind: "Relay | None" = None  # the Python relay a Rust relay passes requests to


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def _schema() -> None:
    """The Python relay applies migrations at startup. The Rust relay expects them to be there."""
    with psycopg.connect(ADMIN_DSN, autocommit=True) as conn:
        if not conn.execute("select 1 from pg_database where datname = 'askrelay_test'").fetchone():
            conn.execute("create database askrelay_test")
    asyncio.run(store.migrate())


def start_relay(kind: str, extra: dict | None = None) -> Relay:
    port = _free_port()
    log = ROOT / "relay" / ".pytest_cache" / f"contract-{kind}-{port}.log"
    log.parent.mkdir(exist_ok=True)
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, **(extra or {}), "PORT": str(port)}
    if kind == "python":
        command, cwd = [sys.executable, "-m", "uvicorn", "app.main:app", "--port", str(port)], ROOT / "relay"
    else:
        command, cwd = [str(RUST_RELAY)], ROOT
    process = subprocess.Popen(command, cwd=cwd, env=env, stdout=log.open("w"), stderr=subprocess.STDOUT)
    relay = Relay(kind, f"http://127.0.0.1:{port}", process, log)
    for _ in range(150):
        if process.poll() is not None:
            break
        try:
            if httpx.get(f"{relay.base}/healthz", timeout=1).status_code == 200:
                return relay
        except httpx.HTTPError:
            time.sleep(0.1)
    stop_relay(relay)
    raise RuntimeError(f"the {kind} relay did not start:\n{log.read_text()[-2000:]}")


def stop_relay(relay: Relay) -> None:
    if relay.process.poll() is None:
        relay.process.terminate()
        try:
            relay.process.wait(5)
        except subprocess.TimeoutExpired:
            relay.process.kill()
            relay.process.wait(5)
    if relay.behind is not None:
        stop_relay(relay.behind)


def start_pair(rust_extra: dict | None = None, python_extra: dict | None = None) -> Relay:
    """The two relays as they run in service: Rust in front, the Python relay behind it."""
    behind = start_relay("python", python_extra)
    try:
        front = start_relay("rust", {**(rust_extra or {}), "PYTHON_RELAY_URL": behind.base})
    except BaseException:
        stop_relay(behind)
        raise
    front.behind = behind
    return front


@pytest.fixture(scope="module", params=["python", "rust", "proxy"])
def relay(request):
    if request.param != "python" and not RUST_RELAY.exists():
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    _schema()
    started = start_pair({"ASKS_VIA": "python"}) if request.param == "proxy" else start_relay(request.param)
    yield started
    stop_relay(started)


def db(sql: str, params: tuple = ()) -> list[tuple]:
    with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
        return conn.execute(sql, params).fetchall()


def token(name: str) -> dict:
    (user_id, version), = db(
        "insert into users (name) values (%s) on conflict (name) do update set revoked_at = null "
        "returning id, token_version", (name,))
    return {"Authorization": "Bearer " + config.make_token(user_id, version)}


def new_session(relay: Relay, headers: dict) -> str:
    response = httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={"device_label": "contract"})
    assert response.status_code == 201, response.text
    return response.json()["session_id"]


def ask(relay: Relay, headers: dict, session_id: str, *, key=None, deadline=10, images=1, payload=JPEG, note=None,
        send_key=True) -> httpx.Response:
    extra = {"Idempotency-Key": str(key or uuid.uuid4())} if send_key else {}
    data = {"deadline_s": str(deadline)} | ({"note": note} if note else {})
    return httpx.post(
        f"{relay.base}/v1/sessions/{session_id}/asks", headers={**headers, **extra, "X-Client-Prep-Ms": "41"},
        data=data, files=[("images", ("q.jpg", payload, "image/jpeg")) for _ in range(images)], timeout=60,
    )


def events(response: httpx.Response) -> list[tuple[str, dict]]:
    assert response.status_code == 200, response.text
    assert response.headers["content-type"].startswith("text/event-stream")
    out, name = [], None
    for line in response.text.splitlines():
        if line.startswith("event: "):
            name = line[7:]
        elif line.startswith("data: "):
            out.append((name, json.loads(line[6:])))
    return out


def model_calls(ask_id: str) -> list[str]:
    return [status for status, in db("select status from llm_calls where ask_id = %s", (ask_id,))]


# ------------------------------------------------------------------------------- the contract


def test_auth_fails_closed(relay):
    sessions = f"{relay.base}/v1/sessions"
    assert httpx.post(sessions, json={"device_label": "x"}).status_code == 401
    headers = token("contract-alice")
    forged = {"Authorization": headers["Authorization"][:-4] + ("0000" if not headers["Authorization"].endswith("0000") else "1111")}
    assert httpx.post(sessions, headers=forged, json={"device_label": "x"}).status_code == 401
    unknown = {"Authorization": "Bearer " + config.make_token(uuid.uuid4(), 1)}
    assert httpx.post(sessions, headers=unknown, json={"device_label": "x"}).status_code == 401
    assert httpx.post(sessions, headers={"Authorization": "Bearer nonsense"}, json={"device_label": "x"}).status_code == 401
    assert httpx.post(sessions, headers=headers, json={"device_label": "x"}).status_code == 201
    health = httpx.get(f"{relay.base}/healthz").json()
    assert health["ok"] is True and health["kind"] == "mac" and health["name"]
    assert httpx.post(f"{relay.base}/v1/warm", headers=headers).status_code == 204
    assert httpx.post(f"{relay.base}/v1/warm").status_code == 401


def test_session_reports_deadlines_and_profiles(relay):
    headers = token("contract-alice")
    response = httpx.post(f"{relay.base}/v1/sessions", headers=headers,
                          json={"device_label": "iPhone 17", "subject": "culture générale", "locale": "fr-FR"})
    body = response.json()
    assert response.status_code == 201 and uuid.UUID(body["session_id"])
    assert body["provider"] == "fake" and body["deadlines"] == [5, 10, 30, 60] and body["default_deadline_s"] == 10
    assert body["profiles"] == {"5": "fake", "10": "fake", "30": "fake", "60": "fake"}
    assert httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={}).status_code == 422
    assert httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={"device_label": ""}).status_code == 422
    stored = httpx.get(f"{relay.base}/v1/sessions/{body['session_id']}", headers=headers).json()
    assert stored["session"]["subject"] == "culture générale" and stored["session"]["ended_at"] is None and stored["asks"] == []


def test_ask_streams_answer_first_and_stores_everything(relay):
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    got = events(ask(relay, headers, session_id))
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    accepted, answer, review, done = (data for _, data in got)
    assert accepted["deadline_s"] == 10 and accepted["model"] == "fake" and accepted["ask_id"] == done["ask_id"]
    assert answer["answers"][0]["answer"] and answer["answers"][0]["index"] == 1 and answer["late"] is False
    question = review["questions"][0]
    assert question["question_text"] and question["kind"] in ("mcq", "blank") and review["issues"] == []
    assert set(question) == {"id", "index", "kind", "lang", "question_text", "choices", "answer", "answer_text",
                             "accepted", "explanation", "confidence"}
    assert done["status"] == "answered" and done["model"] == "fake" and done["issues"] == []
    assert done["overhead_ms"] < 200 and done["ttfa_ms"] <= done["total_ms"]

    stored = httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=headers).json()["asks"]
    assert len(stored) == 1 and stored[0]["ask_id"] == done["ask_id"] and stored[0]["status"] == "answered"
    assert stored[0]["questions"][0]["id"] == question["id"] and stored[0]["questions"][0]["answer"] == question["answer"]
    assert model_calls(done["ask_id"]) == ["ok"]
    (images, prep_ms, pre_model_us, status), = db(
        "select images, client_prep_ms, pre_model_us, status from asks where id = %s", (done["ask_id"],))
    assert prep_ms == 41 and pre_model_us > 0 and status == "answered"
    assert images[0]["bytes"] == len(JPEG) and images[0]["key"].endswith(f"{done['ask_id']}-1.jpg")
    assert store.s3().get_object(Bucket=config.S3_BUCKET, Key=images[0]["key"])["Body"].read() == JPEG


def test_events_arrive_as_they_happen(relay):
    # On the wire, not only in order: the answer is useless if it waits for the review.
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    arrived, started = {}, time.monotonic()
    with httpx.stream(
        "POST", f"{relay.base}/v1/sessions/{session_id}/asks", timeout=30,
        headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
        data={"deadline_s": "10", "note": "fake:ttfa=0.3,review=1.2"}, files=[("images", ("q.jpg", JPEG, "image/jpeg"))],
    ) as response:
        for line in response.iter_lines():
            if line.startswith("event: "):
                arrived[line[7:]] = time.monotonic() - started
    assert list(arrived) == ["accepted", "answer", "review", "done"]
    assert arrived["accepted"] < 0.25 and 0.25 < arrived["answer"] < 1.0
    assert arrived["review"] - arrived["answer"] > 0.9  # the answer was on the phone a second before the review


def test_retry_with_same_key_replays_without_a_second_model_call(relay):
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    key = uuid.uuid4()
    first = events(ask(relay, headers, session_id, key=key))
    again = events(ask(relay, headers, session_id, key=key))
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert again[-1][1]["ask_id"] == first[-1][1]["ask_id"] and again[-1][1]["status"] == "answered"
    assert again[1][1]["answers"] == first[1][1]["answers"]
    assert again[2][1]["questions"][0]["id"] == first[2][1]["questions"][0]["id"]
    assert model_calls(first[-1][1]["ask_id"]) == ["ok"]


def test_two_identical_requests_at_once_share_one_model_call(relay):
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    key = uuid.uuid4()
    with ThreadPoolExecutor(2) as threads:
        results = list(threads.map(lambda _: events(ask(relay, headers, session_id, key=key, note="fake:ttfa=0.4")), range(2)))
    ids = {result[-1][1]["ask_id"] for result in results}
    assert len(ids) == 1 and all(result[-1][0] == "done" and result[-1][1]["status"] == "answered" for result in results)
    assert all([name for name, _ in result] == ["accepted", "answer", "review", "done"] for result in results)
    assert model_calls(ids.pop()) == ["ok"]


def test_slow_model_times_out_then_answers_late(relay):
    headers = token("contract-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=5, note="fake:ttfa=5.4,review=0.05"))
    assert [name for name, _ in got] == ["accepted", "timeout", "answer", "review", "done"]
    assert got[1][1] == {"deadline_s": 5} and got[2][1]["late"] is True and got[-1][1]["status"] == "late"


def test_no_reply_before_the_hard_cap_fails(relay):
    headers = token("contract-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=5, note="fake:ttfa=30"))  # the cap is 5 + 1 s
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    assert got[-1][1]["status"] == "failed" and got[-1][1]["issues"] and got[-1][1]["ttfa_ms"] is None
    assert model_calls(got[-1][1]["ask_id"]) == ["timeout"]  # every attempt leaves an llm_calls row


def test_validation_and_session_state(relay):
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    assert ask(relay, headers, session_id, deadline=7).status_code == 422
    assert ask(relay, headers, session_id, images=5).status_code == 422
    assert ask(relay, headers, session_id, send_key=False).status_code == 422
    assert ask(relay, headers, session_id, payload=b"\x89PNG\r\n\x1a\n" + b"0" * 50).status_code == 415
    assert ask(relay, headers, session_id, payload=b"\xff\xd8\xff\xe0" + b"0" * 700_000).status_code == 413
    assert ask(relay, headers, str(uuid.uuid4())).status_code == 404
    assert httpx.get(f"{relay.base}/v1/sessions/{uuid.uuid4()}", headers=headers).status_code == 404
    summary = httpx.post(f"{relay.base}/v1/sessions/{session_id}/end", headers=headers)
    assert summary.status_code == 200 and summary.json()["asks"] == 0
    assert set(summary.json()) == {"asks", "questions", "inside_deadline", "p50_ttfa_ms", "p50_overhead_ms", "cost_usd"}
    assert ask(relay, headers, session_id).status_code == 409
    assert httpx.post(f"{relay.base}/v1/sessions/{uuid.uuid4()}/end", headers=headers).status_code == 404


def test_users_cannot_see_each_other(relay):
    alice, bob = token("contract-alice"), token("contract-bob")
    session_id = new_session(relay, alice)
    done = events(ask(relay, alice, session_id))[-1][1]
    assert done["status"] == "answered"
    assert httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=bob).status_code == 404
    assert ask(relay, bob, session_id).status_code == 404
    assert httpx.post(f"{relay.base}/v1/sessions/{session_id}/end", headers=bob).status_code == 404
    assert httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=alice).json()["session"]["ended_at"] is None


def test_the_words_of_a_search_are_in_no_log(relay):
    """Never log question text. The words of a search travel in the query of GET /v1/search,
    which uvicorn's access line would repeat: the Python relay drops the query from that line."""
    python = relay.behind or relay
    if python.kind != "python":
        pytest.skip("the search is the Python relay's: the Rust relay alone has nobody to pass it to")
    headers = token("contract-alice")
    words = f"zebrafish quasar {uuid.uuid4().hex}"
    found = httpx.get(f"{relay.base}/v1/search", params={"q": words, "k": 3}, headers=headers)
    assert found.status_code == 200, found.text
    line = '"GET /v1/search HTTP/1.1" 200'  # the request is still logged: its path and status, not its words
    for _ in range(50):
        if line in python.log.read_text():
            break
        time.sleep(0.05)
    for log in {relay.log, python.log}:
        text = log.read_text()
        assert "zebrafish" not in text and "quasar" not in text and words.split()[-1] not in text and "?q=" not in text
    assert line in python.log.read_text()

