"""Relay tests: fake model, fake embeddings, a test database and a test bucket.

Needs `docker compose up -d` (Postgres + S3). No network, no API spend.
The `client` fixture is in conftest.py: the account tests (accounts/) drive the same app.
"""

import asyncio
import json
import socket
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest
from botocore.client import BaseClient
from botocore.exceptions import ClientError, ReadTimeoutError

from app import config, grading, llm, photos, store, users
from app.asks import flights
from harness import JPEG, events
from in_process import ask, auth, new_session, run


def llm_calls(client, ask_id: str) -> int:
    """Count the model calls of an ask.

    Args:
        client (TestClient): The app.
        ask_id (str): The ask.

    Returns:
        int: How many llm_calls rows it left.
    """
    rows = run(client, store.db._all, "select count(*) as n from llm_calls where ask_id = %s", (ask_id,))
    return rows[0]["n"]


# ---------------------------------------------------------------------------------- auth


def test_auth_fails_closed(client):
    """No token, a forged signature and a user who does not exist are all a 401. /healthz needs no token.

    Args:
        client (TestClient): The app.
    """
    assert client.post("/v1/sessions", json={"device_label": "x"}).status_code == 401
    headers = auth(client, "alice")
    forged = headers["Authorization"][:-4] + "0000"
    assert client.post("/v1/sessions", headers={"Authorization": forged}, json={"device_label": "x"}).status_code == 401
    unknown = {"Authorization": "Bearer " + config.make_token(uuid.uuid4(), 1)}
    assert client.post("/v1/sessions", headers=unknown, json={"device_label": "x"}).status_code == 401
    assert client.post("/v1/sessions", headers=headers, json={"device_label": "x"}).status_code == 201
    assert client.get("/healthz").json() == {"ok": True, "name": config.RELAY_NAME, "kind": "mac"}


def test_revoked_token_is_rejected(client):
    """Revoking moves the version that is signed into every token, so the old signature no longer fits.

    The user cache is emptied here: in service it would accept the token for up to 30 seconds more.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "carol")
    assert client.get("/v1/sessions", headers=headers).status_code == 200
    run(client, store.accounts.revoke_user, "carol")
    users._user_cache.clear()
    assert client.get("/v1/sessions", headers=headers).status_code == 401


# --------------------------------------------------------------------------- the ask path


def test_ask_streams_answer_first_and_stores_everything(client):
    """One ask, end to end: the events in order, then what Postgres and S3 hold of it.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    resp = ask(client, headers, session_id)
    assert resp.status_code == 200 and resp.headers["content-type"].startswith("text/event-stream")
    got = events(resp)
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    answer, review, done = got[1][1], got[2][1], got[3][1]
    assert answer["answers"][0]["answer"] and answer["late"] is False
    question = review["questions"][0]
    assert question["question_text"] and question["kind"] in ("mcq", "blank")
    assert done["status"] == "answered" and done["overhead_ms"] < 200 and done["ttfa_ms"] <= done["total_ms"]

    stored = client.get(f"/v1/sessions/{session_id}", headers=headers).json()["asks"]
    assert len(stored) == 1 and stored[0]["ask_id"] == done["ask_id"]
    assert stored[0]["questions"][0]["id"] == question["id"]
    assert llm_calls(client, done["ask_id"]) == 1
    row = run(
        client,
        store.db._one,
        "select images, client_prep_ms, pre_model_us, overhead_ms from asks where id = %s",
        (done["ask_id"],),
    )
    assert row["client_prep_ms"] == 41
    assert row["pre_model_us"] >= row["overhead_ms"] * 1000  # the whole path contains the handler's part
    assert run(client, photos.get_image, row["images"][0]["key"]) == JPEG  # the photo is in S3
    image = client.get(f"/v1/questions/{question['id']}/image", headers=headers)
    assert image.status_code == 200 and image.content == JPEG


def test_photo_upload_starts_after_the_answer(client, monkeypatch):
    """The upload waits for the answer: beside the model call it would slow the other asks of a burst.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Slows the model to 0.3 s, and notes when the upload starts.
    """
    monkeypatch.setattr(llm.fake, "FAKE_TTFA_S", 0.3)
    started, real = [], photos.put_images

    async def recording(*args):
        """Note the time, then upload as usual.

        Args:
            *args (object): Those of photos.put_images.

        Returns:
            list[dict]: What put_images returned.
        """
        started.append(time.perf_counter())
        return await real(*args)

    monkeypatch.setattr(photos, "put_images", recording)
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    t0 = time.perf_counter()
    done = events(ask(client, headers, session_id))[-1][1]
    assert done["status"] == "answered" and len(started) == 1
    assert started[0] - t0 >= 0.3  # not beside the model call: once the answer is out
    row = run(client, store.db._one, "select images from asks where id = %s", (done["ask_id"],))
    assert run(client, photos.get_image, row["images"][0]["key"]) == JPEG  # and stored before `done`


def test_retry_with_same_key_replays_without_a_second_model_call(client):
    """A phone that lost the reply asks again: the same ask and question ids come back, and nothing is paid twice.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    key = uuid.uuid4()
    first = events(ask(client, headers, session_id, key=key))
    again = events(ask(client, headers, session_id, key=key))
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert again[-1][1]["ask_id"] == first[-1][1]["ask_id"]
    assert again[2][1]["questions"][0]["id"] == first[2][1]["questions"][0]["id"]
    assert llm_calls(client, first[-1][1]["ask_id"]) == 1


def test_two_identical_requests_at_once_share_one_model_call(client, monkeypatch):
    """The second request joins the ask that is still running.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Slows the model to 0.4 s, so that the two requests overlap.
    """
    monkeypatch.setattr(llm.fake, "FAKE_TTFA_S", 0.4)
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    key = uuid.uuid4()
    with ThreadPoolExecutor(2) as threads:
        results = list(threads.map(lambda _: events(ask(client, headers, session_id, key=key)), range(2)))
    ids = {result[-1][1]["ask_id"] for result in results}
    assert len(ids) == 1 and all(result[-1][0] == "done" for result in results)
    assert llm_calls(client, ids.pop()) == 1


def test_nobody_is_let_in_before_the_owner_of_a_key_is_known(client, monkeypatch):
    """Whose key it is takes a round trip to say. Until then a second user neither joins an ask nor blocks its owner.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Makes that round trip last 0.3 s, so that two requests meet in it.
    """
    alice, bob = auth(client, "alice"), auth(client, "bob")
    hers, his = new_session(client, alice), new_session(client, bob)
    stored, fresh = uuid.uuid4(), uuid.uuid4()
    done = events(ask(client, alice, hers, key=stored))[-1][1]
    real = store.asks.precheck

    async def slow(*args):
        """Read as usual, and hand the result over late.

        Args:
            *args (object): Those of store.asks.precheck.

        Returns:
            tuple[dict | None, dict | None]: What precheck returned.
        """
        result = await real(*args)
        await asyncio.sleep(0.3)
        return result

    monkeypatch.setattr(store.asks, "precheck", slow)
    for key, first, second in ((stored, (bob, his), (alice, hers)), (fresh, (alice, hers), (bob, his))):
        with ThreadPoolExecutor(2) as threads:
            replies = [threads.submit(ask, client, *first, key=key)]
            time.sleep(0.1)  # the first one now waits for its round trip
            replies.append(threads.submit(ask, client, *second, key=key))
            by_user = dict(zip((id(first[0]), id(second[0])), (reply.result() for reply in replies)))
        assert by_user[id(bob)].status_code == 409, by_user[id(bob)].text
        mine = events(by_user[id(alice)])
        assert mine[-1][1]["status"] == "answered" and (key == fresh or mine[-1][1]["ask_id"] == done["ask_id"])
        assert llm_calls(client, mine[-1][1]["ask_id"]) == 1
    assert flights.INFLIGHT == {}


def test_a_key_is_no_longer_running_when_done_goes_out(client, monkeypatch):
    """A retry sent the instant `done` is read must find the stored state, not the stream that just ended.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Looks at the running asks at every `done`.
    """
    running, real = [], flights.Flight.emit

    async def looking(self, name, data):
        """Note whether the ask still counts as running, then send the event.

        Args:
            self (flights.Flight): The ask.
            name (str): The event.
            data (dict): Its fields.
        """
        if name == "done":
            running.append(self in flights.INFLIGHT.values())
        await real(self, name, data)

    monkeypatch.setattr(flights.Flight, "emit", looking)
    headers = auth(client, "alice")
    session_id, key = new_session(client, headers), uuid.uuid4()
    for note in ("fake:fail", None, None):  # a failure, its next run, a replay
        ask(client, headers, session_id, key=key, note=note)
    assert running == [False, False, False]


def test_uploads_that_hang_leave_the_shared_threads_alone(client, monkeypatch):
    """boto3 blocks a thread that nothing can stop. Forty hung uploads must not take those of everything else.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Makes every call to the photo store wait.
    """
    released = threading.Event()
    monkeypatch.setattr(BaseClient, "_make_api_call", lambda *_: released.wait(20))

    async def crowd() -> None:
        """Start the uploads, then ask for one of the threads that embeddings and the rest use."""
        uploads = [asyncio.create_task(photos.put_images(uuid.uuid4(), uuid.uuid4(), [JPEG])) for _ in range(40)]
        await asyncio.sleep(0.1)
        try:
            await asyncio.wait_for(asyncio.to_thread(int), 1)
        finally:
            released.set()
            await asyncio.gather(*uploads)

    run(client, crowd)


def test_the_thread_of_an_upload_ends_soon_after_its_limit(monkeypatch):
    """The relay goes on after STORE_LIMIT_S. The thread it leaves behind waits for a silent store one second more.

    Args:
        monkeypatch (pytest.MonkeyPatch): Puts a store that accepts and never answers in place.
    """
    with socket.create_server(("127.0.0.1", 0)) as silent:
        monkeypatch.setattr(config, "S3_ENDPOINT", f"http://127.0.0.1:{silent.getsockname()[1]}")
        photos._uploader.cache_clear()
        started = time.monotonic()
        with pytest.raises(ReadTimeoutError):
            photos._put("a.jpg", JPEG)
        assert photos.STORE_LIMIT_S <= time.monotonic() - started < photos.STORE_LIMIT_S + 2
    photos._uploader.cache_clear()


def test_slow_model_times_out_then_answers_late(client, monkeypatch):
    """Past the deadline the phone is told so, and still gets the answer, marked late.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Adds a deadline of 0.2 s, and a model that takes 0.5 s.
    """
    monkeypatch.setattr(config, "DEADLINES", (0.2, 5, 10, 30, 60))
    monkeypatch.setattr(llm.fake, "FAKE_TTFA_S", 0.5)
    headers = auth(client, "alice")
    got = events(ask(client, headers, new_session(client, headers), deadline=0.2))
    assert [name for name, _ in got] == ["accepted", "timeout", "answer", "review", "done"]
    assert got[2][1]["late"] is True and got[-1][1]["status"] == "late"


def test_no_reply_before_the_hard_cap_fails(client, monkeypatch):
    """Deadline plus grace is the end: the ask fails with a reason, and the call is on record as a timeout.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Deadline 0.1 s, grace 0.2 s, a model that takes 2 s.
    """
    monkeypatch.setattr(config, "DEADLINES", (0.1, 5, 10, 30, 60))
    monkeypatch.setattr(config, "GRACE", 0.2)
    monkeypatch.setattr(llm.fake, "FAKE_TTFA_S", 2.0)
    headers = auth(client, "alice")
    got = events(ask(client, headers, new_session(client, headers), deadline=0.1))
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    assert got[-1][1]["status"] == "failed" and got[-1][1]["issues"]
    status = run(client, store.db._one, "select status from llm_calls where ask_id = %s", (got[-1][1]["ask_id"],))
    assert status["status"] == "timeout"  # every attempt leaves an llm_calls row


def test_validation_and_session_state(client, monkeypatch):
    """Each mistake has its status: 422, 415, 413, 404, and 409 once the session has ended.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Lowers the size limit to 64 bytes, for one ask.
    """
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    assert ask(client, headers, session_id, deadline=7).status_code == 422
    assert ask(client, headers, session_id, images=config.MAX_IMAGES + 1).status_code == 422
    assert ask(client, headers, session_id, payload=b"\x89PNG\r\n\x1a\n" + b"0" * 50).status_code == 415
    monkeypatch.setattr(config, "MAX_IMAGE_BYTES", 64)
    assert ask(client, headers, session_id).status_code == 413
    monkeypatch.undo()
    assert ask(client, headers, str(uuid.uuid4())).status_code == 404
    summary = client.post(f"/v1/sessions/{session_id}/end", headers=headers)
    assert summary.status_code == 200 and summary.json()["asks"] == 0
    assert ask(client, headers, session_id).status_code == 409


def test_users_cannot_see_each_other(client):
    """Someone else's session, photo or question is a 404, as if it did not exist.

    Args:
        client (TestClient): The app.
    """
    alice, bob = auth(client, "alice"), auth(client, "bob")
    session_id = new_session(client, alice)
    done = events(ask(client, alice, session_id))[-1][1]
    question_id = client.get(f"/v1/sessions/{session_id}", headers=alice).json()["asks"][0]["questions"][0]["id"]
    assert client.get(f"/v1/sessions/{session_id}", headers=bob).status_code == 404
    assert ask(client, bob, session_id).status_code == 404
    assert client.get(f"/v1/questions/{question_id}/image", headers=bob).status_code == 404
    assert (
        client.post("/v1/practice/attempts", headers=bob, json={"question_id": question_id, "given": "A"}).status_code
        == 404
    )
    assert done["status"] == "answered"


# --------------------------------------------------------------------- practice and search


def test_practice_hides_answers_and_grades(client):
    """The question goes out without its answer and key errors. They come back with the attempt.

    A wrong choice gets its own key error, a blank forgives case, accents and spaces, and an empty
    answer (the time ran out) counts as wrong.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "dora")
    session_id = new_session(client, headers)
    for _ in range(len(llm.fake._FAKE_BANK)):  # one of each canned question
        ask(client, headers, session_id)
    stored = {q["question_text"]: q for q in client.get("/v1/questions", headers=headers).json()}
    mcq = stored["Quelle est la capitale de l'Australie ?"]
    blank = stored["« Le Malade imaginaire » a été écrit par ___."]

    nxt = client.get("/v1/practice/next?lang=fr&kind=mcq", headers=headers).json()
    assert nxt["question"]["id"] == mcq["id"] and nxt["stats"]["attempts"] == 0
    assert "answer" not in nxt["question"] and all(set(c) == {"label", "text"} for c in nxt["question"]["choices"])

    wrong = client.post(
        "/v1/practice/attempts",
        headers=headers,
        json={"question_id": mcq["id"], "given": "a", "elapsed_ms": 1200, "deadline_s": 10},
    ).json()
    assert wrong["correct"] is False and wrong["answer"] == "B"
    assert wrong["key_error"] == "plus grande ville, pas la capitale"
    right = client.post("/v1/practice/attempts", headers=headers, json={"question_id": mcq["id"], "given": "B"}).json()
    assert right["correct"] is True and right["key_error"] == "" and right["stats"]["attempts"] == 2
    assert right["stats"]["accuracy"] == 0.5

    accent = client.post(
        "/v1/practice/attempts", headers=headers, json={"question_id": blank["id"], "given": "  MOLIERE. "}
    ).json()
    assert accent["correct"] is True
    timeout = client.post(
        "/v1/practice/attempts", headers=headers, json={"question_id": blank["id"], "given": ""}
    ).json()
    assert timeout["correct"] is False and timeout["answer_text"] == "Molière"
    assert client.get("/v1/practice/next?lang=en&kind=blank", headers=headers).json()["question"]["lang"] == "en"


def test_an_attempt_sent_again_counts_once(client):
    """A page that lost the reply sends the same attempt_id again: one attempt, and the same reply.

    Without the id, or with another one, each answer counts. An id that is no UUID is refused.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "again-" + uuid.uuid4().hex[:8])
    ask(client, headers, new_session(client, headers))
    question_id = client.get("/v1/questions", headers=headers).json()[0]["id"]
    body = {"question_id": question_id, "given": "?", "elapsed_ms": 900, "deadline_s": 10}
    key = str(uuid.uuid4())

    first = client.post("/v1/practice/attempts", headers=headers, json={**body, "attempt_id": key})
    again = client.post("/v1/practice/attempts", headers=headers, json={**body, "attempt_id": key})
    assert first.status_code == again.status_code == 200 and first.json() == again.json()
    assert first.json()["stats"]["attempts"] == 1
    rows = run(client, store.db._all, "select id, elapsed_ms from attempts where question_id = %s", (question_id,))
    assert [(str(row["id"]), row["elapsed_ms"]) for row in rows] == [(key, 900)]

    for more in ({}, {"attempt_id": None}, {"attempt_id": str(uuid.uuid4())}):
        last = client.post("/v1/practice/attempts", headers=headers, json={**body, **more}).json()
    assert last["stats"]["attempts"] == 4
    refused = client.post("/v1/practice/attempts", headers=headers, json={**body, "attempt_id": "not-a-uuid"})
    assert refused.status_code == 422


def test_an_attempt_id_of_someone_else_changes_nothing(client):
    """Another user's attempt with the same id stays as it was, and the reply says nothing about it.

    Args:
        client (TestClient): The app.
    """
    names = [f"{who}-{uuid.uuid4().hex[:8]}" for who in ("owner", "other")]
    owner, other = (auth(client, name) for name in names)
    key, question = str(uuid.uuid4()), {}
    for headers in (owner, other):
        ask(client, headers, new_session(client, headers))
        question[headers["Authorization"]] = client.get("/v1/questions", headers=headers).json()[0]["id"]

    def attempt(headers: dict, given: str) -> dict:
        """Answer the user's own question, always under the same attempt_id.

        Args:
            headers (dict): The Authorization header.
            given (str): The answer.

        Returns:
            dict: The reply.
        """
        body = {"question_id": question[headers["Authorization"]], "given": given, "attempt_id": key}
        resp = client.post("/v1/practice/attempts", headers=headers, json=body)
        assert resp.status_code == 200, resp.text
        return resp.json()

    attempt(owner, "the owner's answer")
    sql = "select user_id, question_id, given, correct, created_at from attempts where id = %s"
    before = run(client, store.db._all, sql, (key,))
    reply = attempt(other, "another answer")
    assert "the owner's answer" not in json.dumps(reply) and reply["stats"]["attempts"] == 0
    assert run(client, store.db._all, sql, (key,)) == before and before[0]["given"] == "the owner's answer"


def test_semantic_search_finds_the_question(client):
    """A question can be found soon after its ask: its embedding is stored in the background.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "erin")
    session_id = new_session(client, headers)
    for _ in range(len(llm.fake._FAKE_BANK)):
        ask(client, headers, session_id)
    hits = []
    for _ in range(40):  # embeddings are filled in the background
        hits = client.get("/v1/search", headers=headers, params={"q": "capitale de l'Australie", "k": 3}).json()
        if hits:
            break
        time.sleep(0.05)
    assert hits and "Australie" in hits[0]["question_text"] and hits[0]["similarity"] > 0.5


def test_purge_removes_rows_and_photos(client):
    """Deleting a session also deletes its photos in S3, which no database cascade reaches.

    Args:
        client (TestClient): The app.
    """
    headers = auth(client, "fred")
    session_id = new_session(client, headers)
    done = events(ask(client, headers, session_id))[-1][1]
    key = run(client, store.db._one, "select images from asks where id = %s", (done["ask_id"],))["images"][0]["key"]
    run(client, store.retention.delete_session, uuid.UUID(session_id))
    assert client.get(f"/v1/sessions/{session_id}", headers=headers).status_code == 404
    with pytest.raises(ClientError, match="NoSuchKey"):
        run(client, photos.get_image, key)


def test_web_page_is_served(client):
    """The page comes without a token: signing in happens on it.

    Args:
        client (TestClient): The app.
    """
    page = client.get("/")
    assert page.status_code == 200 and "AskRelay" in page.text


# ------------------------------------------------------------------------------ LLM layer


def test_scan_answers_returns_the_array_as_soon_as_it_closes():
    """Nothing before the closing bracket, everything at it, and a bracket inside an answer is not taken for it.

    Code fences, prose around the object and spaces between the tokens are tolerated.
    """
    reply = '{"answers":[{"answer":"B","confidence":0.9},{"answer":"x ] y","confidence":1}],"reviews":[{"kind":"mcq"}'
    close = reply.index("],") + 1
    assert all(llm.reply.scan_answers(reply[:i]) is None for i in range(close))
    assert llm.reply.scan_answers(reply[:close]) == [
        {"answer": "B", "confidence": 0.9},
        {"answer": "x ] y", "confidence": 1},
    ]
    assert llm.reply.scan_answers('```json\n{ "issues": [], "answers" : [ ] ,') == []
    assert llm.reply.parse_reply('Sure!\n```json\n{"answers": [], "reviews": [], "issues": ["blurry"]}\n```')[
        "issues"
    ] == ["blurry"]


def test_profiles_and_anthropic_request_shape(monkeypatch):
    """Each profile becomes the options its model accepts, and none that current models reject.

    Args:
        monkeypatch (pytest.MonkeyPatch): Asks for structured output by schema.
    """
    assert config.parse_profile("claude-opus-5-5@low+fast") == config.Profile("claude-opus-5-5", "low", True)
    assert config.parse_profile("meta/llama-vision:free") == config.Profile("meta/llama-vision:free", None, False)
    assert config.profile_for(5) == config.PROFILES[5] and config.profile_for(7) == config.PROFILES[10]
    monkeypatch.setattr(config, "STRUCTURED", "schema")

    haiku = llm.claude.anthropic_request([JPEG], config.parse_profile("claude-haiku-5-5@off"), None, None)
    assert haiku["thinking"] == {"type": "disabled"} and haiku["output_config"]["effort"] == "low"
    assert "fallbacks" not in haiku and "betas" not in haiku  # Haiku 5.5 has no server-side fallback

    opus = llm.claude.anthropic_request(
        [JPEG, JPEG], config.parse_profile("claude-opus-5-5@medium+fast"), "note", "histoire"
    )
    assert opus["fallbacks"] == "default" and opus["betas"] == ["server-side-fallback-2026-07-01"]
    assert opus["speed"] == "fast" and "thinking" not in opus and opus["output_config"]["effort"] == "medium"
    assert opus["output_config"]["format"] == {"type": "json_schema", "schema": llm.prompt.ANSWER_SCHEMA}
    assert not {"temperature", "top_p", "top_k"} & set(opus)
    blocks = opus["messages"][0]["content"]
    assert [b["type"] for b in blocks] == ["text", "image", "text", "image", "text"] and blocks[-1]["text"] == "note"
    assert "Subject: histoire." in opus["system"] and opus["messages"][-1]["role"] == "user"  # no prefill


def test_scanner_cases_shared_with_the_rust_relay():
    """Both relays read the same replies alike.

    The same file as scanner_agrees_with_the_python_relay_on_the_shared_cases in relay-rs/src/llm/reply.rs.
    """
    cases = json.loads((config.ROOT / "shared" / "scanner_cases.json").read_text(encoding="utf-8"))
    assert len(cases) >= 16
    for case in cases:
        text, expected = case["text"], case["answers"]
        assert llm.reply.scan_answers(text) == expected, case["name"]
        # On the way there: nothing yet, or the final answers. Never a part of them.
        assert all(llm.reply.scan_answers(text[:cut]) in (None, expected) for cut in range(len(text))), case["name"]


def test_openai_compatible_request_shape(monkeypatch):
    """An agent gets the schema in its prompt and no option it may not know. A provider gets it as response_format.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets the provider and the way the schema travels.
    """
    monkeypatch.setattr(config, "PROVIDER", "agent")
    monkeypatch.setattr(config, "STRUCTURED", "prompt")
    agent = llm.openai_compatible.openai_request([JPEG], config.Profile("hermes-agent"), None, None)
    assert "response_format" not in agent and "stream_options" not in agent and "reasoning_effort" not in agent
    assert '"answers"' in agent["messages"][0]["content"]  # the schema travels in the prompt
    assert agent["messages"][1]["content"][1]["image_url"]["url"].startswith("data:image/jpeg;base64,")

    monkeypatch.setattr(config, "PROVIDER", "xai")
    monkeypatch.setattr(config, "STRUCTURED", "schema")
    grok = llm.openai_compatible.openai_request([JPEG], config.parse_profile("some-model@high"), None, None)
    assert grok["response_format"]["json_schema"]["strict"] is True and grok["reasoning_effort"] == "high"
    assert grok["stream"] is True and grok["stream_options"] == {"include_usage": True}


class _StubStream:
    """The SDK's message stream, replaying chunks that are already there."""

    def __init__(self, chunks, stop_reason):
        """Keep what to replay.

        Args:
            chunks (list[str]): The text of the reply, in pieces.
            stop_reason (str): Why the model stopped.
        """
        self._chunks, self._stop = chunks, stop_reason

    async def __aenter__(self):
        """Open the stream.

        Returns:
            _StubStream: Itself.
        """
        return self

    async def __aexit__(self, *exc):
        """Close the stream and let an error through.

        Args:
            *exc (object): The error's type, value and traceback, or three None.

        Returns:
            bool: False: nothing is swallowed.
        """
        return False

    @property
    def text_stream(self):
        """The text of the reply, as it comes.

        Returns:
            AsyncIterator[str]: The chunks, in order.
        """

        async def gen():
            """Give the chunks one by one.

            Yields:
                str: The next piece of text.
            """
            for chunk in self._chunks:
                yield chunk

        return gen()

    async def get_final_message(self):
        """The whole message, once the stream has ended.

        Returns:
            Message: The fields the relay reads: usage, model, stop_reason.
        """
        usage = type("Usage", (), {"input_tokens": 3000, "output_tokens": 400})()
        return type("Message", (), {"usage": usage, "model": "claude-opus-5-5", "stop_reason": self._stop})()


def _stub_anthropic(monkeypatch, chunks, stop_reason):
    """Put a stand-in where the relay takes its Claude client.

    Args:
        monkeypatch (pytest.MonkeyPatch): Replaces llm.claude.anthropic_client.
        chunks (list[str]): The text of the reply, in pieces.
        stop_reason (str): Why the model stopped.

    Returns:
        dict: The arguments of the request, filled in when it is made.
    """
    seen = {}

    class Messages:
        """What the SDK has at client.beta.messages."""

        def stream(self, **kwargs):
            """Record the request and open the stream.

            Args:
                **kwargs (object): The request, as anthropic_request built it.

            Returns:
                _StubStream: The reply.
            """
            seen.update(kwargs)
            return _StubStream(chunks, stop_reason)

    stub = type("Client", (), {"beta": type("Beta", (), {"messages": Messages()})()})()
    monkeypatch.setattr(llm.claude, "anthropic_client", lambda: stub)
    return seen


def _collect(agen):
    """Read an async generator to its end, from a test that is not async.

    Args:
        agen (AsyncIterator): The generator.

    Returns:
        list: Everything it gave.
    """

    async def run_it():
        """Read the generator.

        Returns:
            list: Everything it gave.
        """
        return [item async for item in agen]

    return asyncio.run(run_it())


def test_anthropic_stream_emits_answers_before_the_reply_ends(monkeypatch):
    """The answers are an event of their own, ahead of the reviews and of the cost, which need the whole reply.

    Args:
        monkeypatch (pytest.MonkeyPatch): Puts the stand-in for the Claude client in place.
    """
    reply = json.dumps({"answers": [{"answer": "B", "confidence": 0.9}], "reviews": [{"kind": "mcq"}], "issues": []})
    seen = _stub_anthropic(monkeypatch, [reply[:20], reply[20:45], reply[45:]], "end_turn")
    out = _collect(llm.claude.anthropic_stream([JPEG], config.parse_profile("claude-opus-5-5@low"), None, None))
    assert out[0] == ("answers", [{"answer": "B", "confidence": 0.9}])
    final = out[1][1]
    assert final.status == "ok" and final.data["reviews"] == [{"kind": "mcq"}]
    assert final.cost_usd == pytest.approx((3000 * 4 + 400 * 20) / 1e6) and seen["model"] == "claude-opus-5-5"


def test_anthropic_refusal_and_truncation_are_not_read_as_answers(monkeypatch):
    """stop_reason is read before the content: a refusal is refused, a reply cut short is an error.

    Args:
        monkeypatch (pytest.MonkeyPatch): Puts the stand-in for the Claude client in place.
    """
    profile = config.parse_profile("claude-opus-5-5@low")
    _stub_anthropic(monkeypatch, [], "refusal")
    assert _collect(llm.claude.anthropic_stream([JPEG], profile, None, None))[-1][1].status == "refused"
    _stub_anthropic(monkeypatch, ['{"answers":[{"answer":"B","confi'], "max_tokens")
    assert _collect(llm.claude.anthropic_stream([JPEG], profile, None, None))[-1][1].status == "error"


def test_fake_model_delays_can_come_from_the_note():
    """Only a note that begins with "fake:" sets the delays, and a value that is no number changes nothing."""
    assert llm.fake.fake_delays(None) == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("fake:ttfa=0.4,review=0.1") == (0.4, 0.1)
    assert llm.fake.fake_delays("fake:ttfa=2") == (2.0, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("fake:ttfa=soon") == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("a real note, fake:ttfa=9") == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)


def test_grade_ignores_case_accents_and_punctuation():
    """Any accepted spelling is right. Another answer, another letter or nothing at all is wrong."""
    blank = {"kind": "blank", "answer": "Molière", "answer_text": "Molière", "accepted": ["Jean-Baptiste Poquelin"]}
    assert (
        grading.grade(blank, "moliere")
        and grading.grade(blank, "jean baptiste POQUELIN!")
        and not grading.grade(blank, "Racine")
    )
    mcq = {"kind": "mcq", "answer": "B", "answer_text": "Canberra", "accepted": []}
    assert grading.grade(mcq, " b.") and not grading.grade(mcq, "C") and not grading.grade(mcq, "")
