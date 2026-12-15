"""Black-box contract tests: one suite, run three times.

Against the Python relay, against the Rust relay, and against the Rust relay as a pure proxy in
front of the Python one (ASKS_VIA=python, the way back). Each relay is started as a subprocess on
the test database with the fake model (harness.py). The tests only use HTTP, then read Postgres,
the photo store and the logs: nothing here reaches into a relay's code.
Needs `docker compose up -d`. The Rust runs are skipped until `cargo build --release` has run.
"""

import hashlib
import json
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

import httpx
import pytest

from app import config, photos
from harness import (
    JPEG,
    RUST_RELAY,
    Gate,
    ask,
    db,
    ensure_schema,
    events,
    model_calls,
    new_session,
    start_pair,
    start_relay,
    stop_relay,
    token,
)


@pytest.fixture(scope="module")
def gate():
    """The way of every relay of this file to the photo store.

    `relay` takes this first and gives its `url` to every relay it starts, as the address of the photo store. One gate
    serves all the runs of the file. As long as nobody closes it, the relays do not notice that it is there.

    Returns:
        Gate: Open. A test that closes it takes the `photo_store` fixture.
    """
    return Gate()


@pytest.fixture(scope="module", params=["python", "rust", "proxy"])
def relay(request, gate):
    """The relay under test: Python, then Rust, then Rust passing everything to Python.

    Every test of this file takes this, and all of them run against one relay before the next one starts. For `proxy` it
    calls `start_pair` with `ASKS_VIA` set to `python`: the Rust relay then answers nothing itself and passes each
    request on, which is the way back should its own ask path ever fail. `stop_relay` has to end one run before the next
    begins, because a second Rust relay on the same database would refuse to start.

    Args:
        request (pytest.FixtureRequest): Says which one: python, rust or proxy.
        gate (Gate): Its way to the photo store.

    Yields:
        Relay: Running for all the tests of this file.
    """
    if request.param != "python" and not RUST_RELAY.exists():
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    ensure_schema()
    store = {"S3_ENDPOINT": gate.url}
    started = (
        start_pair({"ASKS_VIA": "python"}, store) if request.param == "proxy" else start_relay(request.param, store)
    )
    yield started
    stop_relay(started)


@pytest.fixture
def photo_store(gate):
    """The way to the photo store, for one test to close.

    The tests of a store that hangs take this together with `relay`: it is the gate with which that relay was started.
    All it adds is the opening at the end, which also happens when the test has failed. So the next test finds a store
    that answers.

    Args:
        gate (Gate): The one the relays use.

    Yields:
        Gate: Open. It is opened again after the test.
    """
    yield gate
    gate.open()


def stored_photos(ask_id: str) -> list[int]:
    """Read which pages of an ask its row says are in the photo store.

    The tests of a store that hangs call this after `watch`. By then `done` has gone out, and the relay writes its list
    of photos into the row before that. It shows what the row says; a test that wants to know whether the photo is
    really there asks the store itself.

    Args:
        ask_id (str): The ask.

    Returns:
        list[int]: Their page numbers, in the order of the row.
    """
    ((images,),) = db("select images from asks where id = %s", (ask_id,))
    return [image["page"] for image in images]


def watch(relay, headers, session_id, *, key, images=1, note=None) -> tuple[dict, dict]:
    """Send an ask with the default deadline, and note when each event arrives.

    The tests of a store that hangs use this instead of `ask`, because there the moment of each event is the point: the
    answer must be out at once although `done` waits for the store. It reads the stream line by line as it comes. The
    clock starts just before the request, so each time holds the upload to the relay as well. Names can serve as keys
    because an ask sends each event at most once.

    Args:
        relay (Relay): The relay to ask.
        headers (dict): The Authorization header.
        session_id (str): The session the ask belongs to.
        key (uuid.UUID): The Idempotency-Key.
        images (int): How many photos to send, all alike.
        note (str | None): The note, which may steer the fake model.

    Returns:
        tuple[dict, dict]: By the name of the event: its data, and the seconds it took to come.
    """
    got, at, name, started = {}, {}, "", time.monotonic()
    with httpx.stream(
        "POST",
        f"{relay.base}/v1/sessions/{session_id}/asks",
        timeout=20,
        headers={**headers, "Idempotency-Key": str(key)},
        data={"note": note} if note else {},
        files=[("images", ("q.jpg", JPEG, "image/jpeg")) for _ in range(images)],
    ) as response:
        assert response.status_code == 200, response.read()
        for line in response.iter_lines():
            if line.startswith("event: "):
                name = line[7:]
                at[name] = time.monotonic() - started
            elif line.startswith("data: "):
                got[name] = json.loads(line[6:])
    return got, at


# ------------------------------------------------------------------------------- the contract


def test_auth_fails_closed(relay):
    """401 without a token, with a forged one, with an unknown user's and with nonsense. /healthz needs none.

    `token` makes Alice and signs for her without asking the relay. Each request then meets the relay's own check,
    `current_user` in `users.py` or in `auth.rs`, and both must refuse the same tries. The good token opens a session
    afterwards: a refusal does not lock the user out. The last two requests go to `/v1/warm`, a route that sends nothing
    back, where a missing check would go unnoticed.

    Args:
        relay (Relay): The relay under test.
    """
    sessions = f"{relay.base}/v1/sessions"
    assert httpx.post(sessions, json={"device_label": "x"}).status_code == 401
    headers = token("contract-alice")
    forged = {
        "Authorization": headers["Authorization"][:-4]
        + ("0000" if not headers["Authorization"].endswith("0000") else "1111")
    }
    assert httpx.post(sessions, headers=forged, json={"device_label": "x"}).status_code == 401
    unknown = {"Authorization": "Bearer " + config.make_token(uuid.uuid4(), 1)}
    assert httpx.post(sessions, headers=unknown, json={"device_label": "x"}).status_code == 401
    assert (
        httpx.post(sessions, headers={"Authorization": "Bearer nonsense"}, json={"device_label": "x"}).status_code
        == 401
    )
    assert httpx.post(sessions, headers=headers, json={"device_label": "x"}).status_code == 201
    health = httpx.get(f"{relay.base}/healthz").json()
    assert health["ok"] is True and health["kind"] == "mac" and health["name"]
    assert httpx.post(f"{relay.base}/v1/warm", headers=headers).status_code == 204
    assert httpx.post(f"{relay.base}/v1/warm").status_code == 401


def test_session_reports_deadlines_and_profiles(relay):
    """The reply lists the deadlines, the default one and the model of each. A device label is required.

    The request is the one the app sends before its first ask, and `create_session` answers in the relay under test. The
    app builds its choice of time limits from this reply and shows which model stands behind each, so both relays must
    name the same fields. Here it is the fake model for every limit, because `start_relay` has set that provider. The
    session is then read back through a second route to show that the subject is stored, because it goes into the prompt
    of each ask.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    response = httpx.post(
        f"{relay.base}/v1/sessions",
        headers=headers,
        json={"device_label": "iPhone 17", "subject": "culture générale", "locale": "fr-FR"},
    )
    body = response.json()
    assert response.status_code == 201 and uuid.UUID(body["session_id"])
    assert body["provider"] == "fake" and body["deadlines"] == [5, 10, 30, 60] and body["default_deadline_s"] == 10
    assert body["profiles"] == {"5": "fake", "10": "fake", "30": "fake", "60": "fake"}
    assert httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={}).status_code == 422
    assert httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={"device_label": ""}).status_code == 422
    stored = httpx.get(f"{relay.base}/v1/sessions/{body['session_id']}", headers=headers).json()
    assert (
        stored["session"]["subject"] == "culture générale"
        and stored["session"]["ended_at"] is None
        and stored["asks"] == []
    )


def test_ask_streams_answer_first_and_stores_everything(relay):
    """One ask, field by field: the four events, then what the history, Postgres and S3 hold of it.

    `token`, `new_session` and `ask` go first, as a phone would do it. In the relay `run_ask` calls the fake model,
    sends the events and ends with `finish_ask`, in Python or in Rust. The fields of a question are compared as a whole
    set, so one that only one of the relays sends is found here. The photo is fetched from the store by the test itself,
    past the gate, and must be the very bytes that were sent.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    got = events(ask(relay, headers, session_id))
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    accepted, answer, review, done = (data for _, data in got)
    assert accepted["deadline_s"] == 10 and accepted["model"] == "fake" and accepted["ask_id"] == done["ask_id"]
    assert answer["answers"][0]["answer"] and answer["answers"][0]["index"] == 1 and answer["late"] is False
    question = review["questions"][0]
    assert question["question_text"] and question["kind"] in ("mcq", "blank") and review["issues"] == []
    assert set(question) == {
        "id",
        "index",
        "kind",
        "lang",
        "question_text",
        "choices",
        "answer",
        "answer_text",
        "accepted",
        "explanation",
        "confidence",
    }
    assert done["status"] == "answered" and done["model"] == "fake" and done["issues"] == []
    assert done["overhead_ms"] < 200 and done["ttfa_ms"] <= done["total_ms"] and done["photos_stored"] is True

    stored = httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=headers).json()["asks"]
    assert len(stored) == 1 and stored[0]["ask_id"] == done["ask_id"] and stored[0]["status"] == "answered"
    assert "photos_stored" not in stored[0]  # said about one try, not kept
    assert (
        stored[0]["questions"][0]["id"] == question["id"] and stored[0]["questions"][0]["answer"] == question["answer"]
    )
    assert model_calls(done["ask_id"]) == ["ok"]
    ((images, prep_ms, pre_model_us, status),) = db(
        "select images, client_prep_ms, pre_model_us, status from asks where id = %s", (done["ask_id"],)
    )
    assert prep_ms == 41 and pre_model_us > 0 and status == "answered"
    assert images[0]["bytes"] == len(JPEG) and images[0]["key"].endswith(f"{done['ask_id']}-1.jpg")
    assert photos.s3().get_object(Bucket=config.S3_BUCKET, Key=images[0]["key"])["Body"].read() == JPEG


def test_events_arrive_as_they_happen(relay):
    """On the wire, not only in order: the answer is useless if it waits for the review.

    The note makes the fake model take its time for the answer and much longer for the review, and the test notes when
    the name of each event comes in. A relay that gathered the events and sent them all at the end would still have them
    in the right order, and would fail here. When the Rust relay is only a proxy, the stream also passes through its
    `proxy`, which must hand on each piece as it comes.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    arrived, started = {}, time.monotonic()
    with httpx.stream(
        "POST",
        f"{relay.base}/v1/sessions/{session_id}/asks",
        timeout=30,
        headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
        data={"deadline_s": "10", "note": "fake:ttfa=0.3,review=1.2"},
        files=[("images", ("q.jpg", JPEG, "image/jpeg"))],
    ) as response:
        for line in response.iter_lines():
            if line.startswith("event: "):
                arrived[line[7:]] = time.monotonic() - started
    assert list(arrived) == ["accepted", "answer", "review", "done"]
    assert arrived["accepted"] < 0.25 and 0.25 < arrived["answer"] < 1.0
    assert arrived["review"] - arrived["answer"] > 0.9  # the answer was on the phone a second before the review


def test_retry_with_same_key_replays_without_a_second_model_call(relay):
    """The replay gives back the stored answers and ids. The model was called once.

    The first ask has ended when the second comes, so there is nothing to join. The Python relay then looks the key up
    in the database, the Rust relay in its memory, and both start `replay`, which sends the stored result as the same
    four events. Answers and ids must be those of the first reply, because the phone may have shown them already.
    `photos_stored` is true without a new upload: no photo is missing.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    key = uuid.uuid4()
    first = events(ask(relay, headers, session_id, key=key))
    again = events(ask(relay, headers, session_id, key=key))
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert again[-1][1]["ask_id"] == first[-1][1]["ask_id"] and again[-1][1]["status"] == "answered"
    assert again[1][1]["answers"] == first[1][1]["answers"]
    assert again[2][1]["questions"][0]["id"] == first[2][1]["questions"][0]["id"]
    assert again[-1][1]["photos_stored"] is True
    assert model_calls(first[-1][1]["ask_id"]) == ["ok"]


def test_a_failed_ask_is_asked_again_under_its_id(relay):
    """A failure is never replayed: the same key runs the model again, and the row is the new request's.

    The first session has ended meanwhile, as when the app was closed: the ask moves to the new one. Once answered
    it is settled, and the next request with the key is a replay.

    The note makes the fake model fail, then the test ends the session. From there one key goes through three requests:
    it is refused in the old session, runs again in a new one, and is replayed in the end. For the second run
    `insert_ask` takes over the row of the key, so the ask leaves the history of the old session and appears in that of
    the new one. Both model calls stay on record. In the last request the note asks for a failure again, and nothing
    happens: a replay does not call the model.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    old_session, key = new_session(relay, headers), uuid.uuid4()
    got = events(ask(relay, headers, old_session, key=key, deadline=5, images=2, note="fake:fail"))
    assert [name for name, _ in got] == ["accepted", "done"]
    failed = got[-1][1]
    assert failed["status"] == "failed" and failed["issues"] and failed["photos_stored"] is True
    assert db("select status, issues, deadline_s from asks where client_id = %s", (key,)) == [
        ("failed", failed["issues"], 5)  # the failure stays on record until the next run
    ]
    assert httpx.post(f"{relay.base}/v1/sessions/{old_session}/end", headers=headers).status_code == 200
    assert ask(relay, headers, old_session, key=key).status_code == 409  # it would run: that needs an open session

    session_id = new_session(relay, headers)
    got = events(ask(relay, headers, session_id, key=key, deadline=30, note="fake:ttfa=0.01"))
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    done = got[-1][1]
    assert got[0][1]["ask_id"] == done["ask_id"] == failed["ask_id"] and done["status"] == "answered"
    assert sorted(model_calls(done["ask_id"])) == ["error", "ok"]  # both attempts are on record
    ((row_id, *row),) = db(
        "select id, session_id, deadline_s, note, status, issues, jsonb_array_length(images), "
        "(select array_agg(distinct q.session_id) from questions q where q.ask_id = a.id) from asks a where client_id = %s",
        (key,),
    )
    assert str(row_id) == failed["ask_id"]
    session = uuid.UUID(session_id)
    assert row == [session, 30, "fake:ttfa=0.01", "answered", [], 1, [session]]
    history = {
        session: httpx.get(f"{relay.base}/v1/sessions/{session}", headers=headers).json()["asks"]
        for session in (old_session, session_id)
    }
    assert history[old_session] == [] and [stored["status"] for stored in history[session_id]] == ["answered"]

    again = events(ask(relay, headers, session_id, key=key, note="fake:fail"))
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert len(model_calls(done["ask_id"])) == 2


def test_the_next_run_of_a_failed_ask_is_joined_and_shows_as_pending(relay):
    """Two requests for a failed ask at once: one model call. Until it ends the row is pending, without old results.

    The first request fails and leaves a row with its reason and its times. Two threads then send the same key again,
    and the fake model takes long enough for the test to read the row meanwhile. `insert_ask`, which the relay runs
    beside the model call, must have emptied it by then: whoever opens the history at that moment sees an ask that is
    running, not the old failure. The later of the two requests has joined the run of the other, so only one more model
    call is on record.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id, key = new_session(relay, headers), uuid.uuid4()
    failed = events(ask(relay, headers, session_id, key=key, note="fake:fail"))[-1][1]
    with ThreadPoolExecutor(2) as threads:
        runs = [
            threads.submit(ask, relay, headers, session_id, key=key, note="fake:ttfa=0.6,review=0.01") for _ in range(2)
        ]
        time.sleep(0.4)
        rows = db(
            "select status, issues, ttfa_ms, total_ms, answered_at, images from asks where client_id = %s", (key,)
        )
        results = [events(run.result()) for run in runs]
    assert rows == [("pending", [], None, None, None, [])]
    assert all(result[-1][1]["status"] == "answered" for result in results)
    assert {data["ask_id"] for result in results for name, data in result if "ask_id" in data} == {failed["ask_id"]}
    assert sorted(model_calls(failed["ask_id"])) == ["error", "ok"]


def test_a_retry_the_instant_done_arrives_is_a_new_run(relay):
    """A failure is never replayed, not even to a phone that asks again the instant it reads `done`.

    This does not prove that the key is free before `done` goes out: the moment between the two is too short to hit.
    For Python, test_a_key_is_no_longer_running_when_done_goes_out does. For Rust, nothing does.

    The fake model fails without any delay, so one key can run many times in a moment. Each time the test stops reading
    at `done` and sends the next request at once. What it counts is in the database: every try has its own row in
    `llm_calls`, all under one ask. If the relay replayed a failure, or let a request join the run that has just ended,
    the phone would still get a `done`, but a row would be missing.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id, key, tries = new_session(relay, headers), uuid.uuid4(), 25
    ids = set()
    with httpx.Client(timeout=30) as phone:
        for _ in range(tries):
            with phone.stream(
                "POST",
                f"{relay.base}/v1/sessions/{session_id}/asks",
                headers={**headers, "Idempotency-Key": str(key)},
                data={"note": "fake:ttfa=0,fail"},
                files=[("images", ("q.jpg", JPEG, "image/jpeg"))],
            ) as response:
                for line in response.iter_lines():
                    if (
                        line.startswith("data: ") and '"status"' in line
                    ):  # `done`: the end of the stream is not waited for
                        ids.add(json.loads(line[6:])["ask_id"])
                        break
    assert len(ids) == 1 and model_calls(ids.pop()) == ["error"] * tries


def test_two_identical_requests_at_once_share_one_model_call(relay):
    """Both requests get every event, from one call.

    Two threads of the test send the same key, and the note makes the model slow enough for them to meet. In the Python
    relay both are tasks on one event loop, and `running` finds the flight, the ask that is already under way. The Rust
    relay works on several threads, so `decide` looks the key up and puts it in under one lock. The later request reads
    the same events, from the first one on. Without this an impatient phone would cost two model calls.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    key = uuid.uuid4()
    with ThreadPoolExecutor(2) as threads:
        results = list(
            threads.map(lambda _: events(ask(relay, headers, session_id, key=key, note="fake:ttfa=0.4")), range(2))
        )
    ids = {result[-1][1]["ask_id"] for result in results}
    assert len(ids) == 1 and all(
        result[-1][0] == "done" and result[-1][1]["status"] == "answered" for result in results
    )
    assert all([name for name, _ in result] == ["accepted", "answer", "review", "done"] for result in results)
    assert model_calls(ids.pop()) == ["ok"]


def test_slow_model_times_out_then_answers_late(relay):
    """A model that needs 5.4 s for a 5 s deadline: first the timeout, then the answer, marked late.

    This runs in real time, with the shortest deadline there is: from outside no other can be set. Beside the model call
    a watcher waits for the deadline and sends `timeout`; the call goes on, and its answer comes within the grace time,
    the seconds a call may run on after its deadline. The second request gets the stored result. The `timeout` is
    missing there, because only the result is stored, but the status is still `late`.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    session_id, key = new_session(relay, headers), uuid.uuid4()
    got = events(ask(relay, headers, session_id, key=key, deadline=5, note="fake:ttfa=5.4,review=0.05"))
    assert [name for name, _ in got] == ["accepted", "timeout", "answer", "review", "done"]
    assert got[1][1] == {"deadline_s": 5} and got[2][1]["late"] is True and got[-1][1]["status"] == "late"
    again = events(ask(relay, headers, session_id, key=key, deadline=5))  # late is an answer: it is replayed
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert again[-1][1]["status"] == "late" and model_calls(got[-1][1]["ask_id"]) == ["ok"]


def test_no_reply_before_the_hard_cap_fails(relay):
    """The call is cut at deadline plus grace, and the ask fails with a reason to show.

    The note tells the fake model to take far longer than any relay waits, and `start_relay` has set the grace time to
    one second. Both relays send `timeout` at the deadline and stop the call a second later, each in its own way: Python
    with a time limit around it, Rust by ending the task of the model. `finish_ask` then writes the row of the call,
    although nothing ever came back. Without that row nobody could see afterwards that the provider had been silent.

    Args:
        relay (Relay): The relay under test.
    """
    headers = token("contract-alice")
    # the cap is 5 + 1 s
    got = events(ask(relay, headers, new_session(relay, headers), deadline=5, note="fake:ttfa=30"))
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    assert got[-1][1]["status"] == "failed" and got[-1][1]["issues"] and got[-1][1]["ttfa_ms"] is None
    assert model_calls(got[-1][1]["ask_id"]) == ["timeout"]  # every attempt leaves an llm_calls row


def test_validation_and_session_state(relay):
    """Each mistake has its status, and an ended session takes no more asks.

    None of these asks reaches the model: both relays check the form, the photos and the session before that, in
    `create_ask`. Python leaves a part of this to FastAPI, Rust does it by hand in `Form.check` and `decide`, and the
    app must not see a difference. `start_relay` has set a low size limit, so a photo that is too large can still be
    sent quickly. The session is then ended and counts no ask, since a refused request leaves no row.

    Args:
        relay (Relay): The relay under test.
    """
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


@pytest.mark.parametrize("deadline", ["nan", "inf", "1e400", "-5", "10.7", "ten", ""])
def test_a_deadline_that_is_not_offered_is_refused(relay, deadline):
    """Never a crash, never rounded, and an empty one is not the same as none.

    Each run puts one odd text into the form field, as any client could. Some of them, such as `nan`, are numbers for
    both languages and still no deadline, so reading a number is not enough: the relay looks for it in the list of those
    it offers. The empty one is a case of its own, because FastAPI takes an empty field for a missing one and the Python
    relay has to look into the form again. The second ask leaves the field out, and its first event must name the
    default.

    Args:
        relay (Relay): The relay under test.
        deadline (str): What the phone sends.
    """
    headers = token("contract-alice")
    session_id = new_session(relay, headers)
    refused = ask(relay, headers, session_id, deadline=deadline)
    assert refused.status_code == 422 and "deadline_s" in refused.text
    assert events(ask(relay, headers, session_id, deadline=None))[0][1]["deadline_s"] == 10  # the relay's default


def test_a_key_belongs_to_the_user_who_sent_it_first(relay):
    """Another user's request with the key is refused, whatever became of the ask, and its owner notices nothing.

    A second thread sends Alice's ask to a slow model, and while it runs the test plays Bob and then Alice's own retry.
    Bob tries her key at three moments, through `refused`: while the ask runs, once it is answered, and when another one
    has failed and waits for its next run. Her two streams must be equal in every field, and Bob's session must stay
    empty. A key only names an ask, the token says who asks: if the key were enough, anybody who got hold of one could
    read the answer.

    Args:
        relay (Relay): The relay under test.
    """
    alice, bob = token("contract-alice"), token("contract-bob")
    hers, his = new_session(relay, alice), new_session(relay, bob)

    def refused(key: uuid.UUID) -> bool:
        """Send Bob's request with a key of Alice.

        The test calls this while Alice's ask runs, after it has been answered, and again after a failure. Bob has a
        good token and a session of his own, so the key is the only thing that can stop him.

        Args:
            key (uuid.UUID): The Idempotency-Key.

        Returns:
            bool: Whether it was turned away with the sentence both relays have for it.
        """
        reply = ask(relay, bob, his, key=key)
        return reply.status_code == 409 and reply.json()["detail"] == "this Idempotency-Key belongs to another ask"

    key = uuid.uuid4()
    with ThreadPoolExecutor(1) as threads:
        running = threads.submit(ask, relay, alice, hers, key=key, note="fake:ttfa=0.8")
        time.sleep(0.4)
        assert refused(key)  # running
        joined = events(ask(relay, alice, hers, key=key))  # her own retry is still let in
        mine = events(running.result())
    assert mine == joined and mine[-1][1]["status"] == "answered" and model_calls(mine[-1][1]["ask_id"]) == ["ok"]
    assert refused(key)  # settled
    key = uuid.uuid4()
    failed = events(ask(relay, alice, hers, key=key, note="fake:fail"))[-1][1]
    assert failed["status"] == "failed" and refused(key)  # it waits for its next run, which is hers to ask for
    assert model_calls(failed["ask_id"]) == ["error"]
    assert httpx.get(f"{relay.base}/v1/sessions/{his}", headers=bob).json()["asks"] == []


# ------------------------------------------------------------- a photo store that does not answer


@pytest.mark.parametrize("how", ["silent", "not accepting"])
def test_a_photo_store_that_hangs_costs_three_seconds_and_no_answer(relay, photo_store, how):
    """The answer is not delayed, `done` comes 3 s later and says that the photos are missing.

    The same request again stores them, under the names they would have had, without a second model call.

    The relay has the gate as its photo store, and the test closes it before the ask. `run_ask` sends the answer first
    and uploads afterwards, so the wait falls between `review` and `done`, until the relay's time limit for the photos
    ends it. After `open` the same key leads to `replay`, which sees that a photo is missing and stores the one this
    request has brought. The third request must not touch the store any more: the gate is closed again, and `done` still
    comes at once. The app needs all this when it says that the photos were not stored and offers to send them again.

    Args:
        relay (Relay): The relay under test.
        photo_store (Gate): Its way to the photo store.
        how (str): silent: connections are taken and nothing is answered. not accepting: not even that.
    """
    headers = token("contract-alice")
    session_id, key = new_session(relay, headers), uuid.uuid4()
    photo_store.close() if how == "silent" else photo_store.stop_accepting()
    got, at = watch(relay, headers, session_id, key=key)
    assert list(at) == ["accepted", "answer", "review", "done"]
    assert at["answer"] < 0.5 and at["review"] < 0.7 and 2.9 < at["done"] < 3.7
    done = got["done"]
    assert done["status"] == "answered" and done["issues"] == [] and done["photos_stored"] is False
    assert stored_photos(done["ask_id"]) == []

    photo_store.open()
    again, at = watch(relay, headers, session_id, key=key)
    assert list(at) == ["accepted", "answer", "review", "done"] and at["done"] < 1
    assert again["done"]["photos_stored"] is True and again["done"]["status"] == "answered"
    assert [q["id"] for q in again["review"]["questions"]] == [q["id"] for q in got["review"]["questions"]]
    assert model_calls(done["ask_id"]) == ["ok"]
    ((images,),) = db("select images from asks where id = %s", (done["ask_id"],))
    name = f"sessions/{session_id}/{done['ask_id']}-1.jpg"
    assert images == [{"page": 1, "key": name, "sha256": hashlib.sha256(JPEG).hexdigest(), "bytes": len(JPEG)}]
    assert photos.s3().get_object(Bucket=config.S3_BUCKET, Key=name)["Body"].read() == JPEG

    photo_store.close()  # nothing is missing any more: the store is not asked again
    again, at = watch(relay, headers, session_id, key=key)
    assert at["done"] < 1 and again["done"]["photos_stored"] is True


def test_pages_stored_before_the_limit_are_kept(relay, photo_store):
    """Three seconds for all the pages together. The next try stores the missing ones only, in the ask's own session.

    Its answer and its review do not wait for the photo store either.

    The gate lets the first of three pages through and holds the second, and one time limit covers them all. Each later
    request with the key is a `replay`: the answer comes from the database at once, then `put_images` goes on with the
    pages that are missing. In the last round the gate has room for exactly two uploads: if the first page were sent
    again, the third would hang. That request comes in another session, yet the names must be those of the session in
    which the ask was made, because `delete_session` looks for photos there.

    Args:
        relay (Relay): The relay under test.
        photo_store (Gate): Its way to the photo store.
    """
    headers = token("contract-alice")
    session_id, key = new_session(relay, headers), uuid.uuid4()
    photo_store.close(after=1)
    got, at = watch(relay, headers, session_id, key=key, images=3)
    assert 2.9 < at["done"] < 3.7 and got["done"]["photos_stored"] is False and got["done"]["status"] == "answered"
    assert stored_photos(got["done"]["ask_id"]) == [1]

    again, at = watch(relay, headers, session_id, key=key, images=3)  # the store still hangs
    assert at["review"] < 0.5 and 2.9 < at["done"] < 3.7 and again["done"]["photos_stored"] is False
    assert stored_photos(got["done"]["ask_id"]) == [1]

    photo_store.open()
    photo_store.close(after=2)  # a third upload would hang
    other_session = new_session(relay, headers)  # the app was opened again meanwhile
    again, at = watch(relay, headers, other_session, key=key, images=3)
    assert at["done"] < 1 and again["done"]["photos_stored"] is True
    ((images,),) = db("select images from asks where id = %s", (got["done"]["ask_id"],))
    assert [image["key"] for image in images] == [
        f"sessions/{session_id}/{got['done']['ask_id']}-{page}.jpg" for page in (1, 2, 3)
    ]


def test_a_failed_ask_says_so_when_the_photo_store_hangs_too(relay, photo_store):
    """The status is the model's, `photos_stored` is the store's. The next run stores the photos itself.

    Two things go wrong at once: the note makes the fake model fail, and the closed gate holds the upload. Also without
    an answer `run_ask` uploads the photos before `done`, so the time limit has to pass here too. With the gate open
    again, the next request with the key is a new run and no replay, since a failure is not final. The app offers a
    different way on for each of the two, so `done` has to tell them apart.

    Args:
        relay (Relay): The relay under test.
        photo_store (Gate): Its way to the photo store.
    """
    headers = token("contract-alice")
    session_id, key = new_session(relay, headers), uuid.uuid4()
    photo_store.close()
    got, at = watch(relay, headers, session_id, key=key, note="fake:fail")
    assert list(at) == ["accepted", "done"] and at["done"] < 3.7
    assert got["done"]["status"] == "failed" and got["done"]["photos_stored"] is False
    photo_store.open()
    again, _ = watch(relay, headers, session_id, key=key)
    assert again["done"]["status"] == "answered" and again["done"]["photos_stored"] is True
    assert stored_photos(got["done"]["ask_id"]) == [1]


def test_users_cannot_see_each_other(relay):
    """Someone else's session can be neither read, nor asked in, nor ended.

    Alice asks one question in her session, then Bob tries to read it, to ask in it and to end it, with a token that is
    valid. The relay must compare the owner each time: in the query, or, for an ask in the Rust relay, in its memory of
    the sessions. The last request is Alice's. Her session is still open, which shows that Bob's try to end it has done
    nothing, and not only that he got a 404.

    Args:
        relay (Relay): The relay under test.
    """
    alice, bob = token("contract-alice"), token("contract-bob")
    session_id = new_session(relay, alice)
    done = events(ask(relay, alice, session_id))[-1][1]
    assert done["status"] == "answered"
    assert httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=bob).status_code == 404
    assert ask(relay, bob, session_id).status_code == 404
    assert httpx.post(f"{relay.base}/v1/sessions/{session_id}/end", headers=bob).status_code == 404
    assert httpx.get(f"{relay.base}/v1/sessions/{session_id}", headers=alice).json()["session"]["ended_at"] is None


def test_the_words_of_a_search_are_in_no_log(relay):
    """Question text is never logged, and the words of a search are question text.

    They travel in the query of GET /v1/search, which uvicorn's access line would repeat: the Python
    relay drops the query from that line.

    The search is a route of the Python relay. When the Rust relay stands in front, the words pass through both, so both
    logs are searched. `NoQueryInAccessLog` in `app/main.py` is what cuts them out of uvicorn's line. The test first
    waits until that line is in the file: a search that came too early would find nothing and prove nothing.

    Args:
        relay (Relay): The relay under test. Skipped for Rust alone.
    """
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
