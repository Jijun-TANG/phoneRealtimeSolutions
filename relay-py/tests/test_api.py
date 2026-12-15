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

    Several tests of the ask path end with this: one row means that the model was asked, and would have been paid, once.
    `finish_ask` writes the row before `done` goes out, so the number is final when the test has the reply. The query
    goes through `run` to the app's own pool of database connections. For a relay that runs as a process, `model_calls`
    in `harness.py` does the same.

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

    The `client` fixture has opened the app, and `auth` makes the only user this test needs. Every request for a session
    has to pass `current_user` before `create_session` runs. The last token that is refused is signed correctly, but for
    a user whom the database does not know: a signature alone is not enough. The good token then opens a session, which
    shows that the refusals came from the check and not from a broken route.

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

    `auth` signs a token for Carol, and the first request puts her row into the memory of `current_user`. `revoke_user`
    then runs on the app's event loop, the one loop that runs all its async code; `app.pair --revoke` makes the same
    call from the command line. The next request has to read the row anew, finds a higher version, computes another
    signature and refuses the token. If it did not, a lost phone could not be shut out.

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

    `auth`, `new_session` and `ask` come first, with the fake model behind them. In the app `create_ask` starts
    `run_ask`, which sends the events, stores the photo and writes everything down with `finish_ask` before `done`. The
    test then looks at the result from every side: the session route, the tables, the photo store and the image route of
    the question. `pre_model_us` counts from the stamp that `Arrival` puts on each request, so it can never be less than
    the time of the handler alone. The question has the same id in the `review` event and in the history, which lets a
    phone find it again.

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

    `run_ask` looks up `put_images` in its module each time, so it takes `recording` without knowing. The model is made
    slow because an upload that started beside it would begin at once, while one that waits for the answer cannot begin
    before 0.3 seconds are over. The last two lines look at the row and into the photo store: later must not mean lost.
    `run_ask` waits for the upload before it sends `done`.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Slows the model to 0.3 s, and notes when the upload starts.
    """
    monkeypatch.setattr(llm.fake, "FAKE_TTFA_S", 0.3)
    started, real = [], photos.put_images

    async def recording(*args):
        """Note the time, then upload as usual.

        `run_ask` starts this as a background task in place of `put_images`, the moment the answer has gone out, and it
        runs beside the rest of the model's reply. The test compares the time it notes with the moment the ask was sent.
        The real upload follows, so the photo is stored as always.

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

    The first ask runs to its end in `run_ask`. When the second one comes, `running` finds nobody at work on the key,
    but `precheck` finds the stored ask and says that it is settled, which means that its result is final. `create_ask`
    then starts `replay`, which sends the stored result as events. The ids match because nothing is made anew. A second
    row in `llm_calls` would mean that every lost connection costs money.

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

    Two threads of the test send the same ask, and the app handles both as tasks on its one event loop. The first to
    arrive puts a `Flight`, the list of events of a running ask, under the key and starts `run_ask`. The other one finds
    it in `running` and reads the same events from the beginning, however late it comes. The single row in `llm_calls`
    proves that it started nothing of its own.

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

    An ask of Alice's is stored first. Then `slow` takes the place of `precheck`, so that the second request of each
    round arrives while the first still waits for the database. In the first round Bob comes first, with the key of her
    stored ask: his flight is refused, only then may hers take the key, and she gets her answer back. In the second
    round she is first with a new key, and Bob, who waits in `running`, is turned away once the key is known to be hers.
    Without that wait she would be refused in the first round, because of a request that had no right to her key.
    `INFLIGHT` is empty at the end: no flight is left behind.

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

        `create_ask` awaits this in place of `precheck`, right after it has put its flight under the key. Only this one
        request sleeps: the event loop goes on, and the second request comes in and waits in `running`. The result is
        the true one, read before the pause.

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

    One key goes through the three ways an ask can take: `run_ask` that fails, `run_ask` again, because a failure is not
    final, and `replay` of the stored answer. `looking` replaces `emit` on the class `Flight`, so it sees the events of
    all three. Each time `leave` must have taken the flight away from its key before `done` is sent. Otherwise a phone
    that asks again at once would join an ask that has nothing more to say.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Looks at the running asks at every `done`.
    """
    running, real = [], flights.Flight.emit

    async def looking(self, name, data):
        """Note whether the ask still counts as running, then send the event.

        `run_ask` and `replay` call this as if it were `emit`, on the app's event loop. When `done` comes by, it looks
        into `INFLIGHT`, the last moment at which the order could still be wrong, and then lets the real `emit` send the
        event. The test reads its notes at the end, one for each ask.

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

    Every call to the photo store now waits for one event, and `run` starts `crowd` on the app's loop, where
    `put_images` belongs. The uploads fill the threads of `_upload_threads`, and the rest of them stand in line there.
    The check itself is inside `crowd`: a tiny piece of work for `asyncio.to_thread` has to come back within a second.
    If the uploads took those threads too, a silent photo store would also stop the search, whose `embed` needs one of
    them.

    Args:
        client (TestClient): The app.
        monkeypatch (pytest.MonkeyPatch): Makes every call to the photo store wait.
    """
    released = threading.Event()
    monkeypatch.setattr(BaseClient, "_make_api_call", lambda *_: released.wait(20))

    async def crowd() -> None:
        """Start the uploads, then ask for one of the threads that embeddings and the rest use.

        `run` puts this on the app's event loop, so the uploads run beside the app's own tasks, as they would in a burst
        of asks. The short pause lets them reach their threads before the question is put. Whatever comes out,
        `released` is set at the end and the uploads are waited for, so no blocked thread is left for the tests that
        follow.
        """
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

    The app takes no part: the test calls `_put` on its own thread, as `put_images` has it done on one of
    `_upload_threads`. `_uploader` remembers its client, so it is made to forget it twice: before, to get one for the
    silent address, and afterwards, so that later tests reach the real store. The time shows that this client waits as
    long as the relay does, and not much longer. With more patience or a second try, a silent store would soon keep all
    the upload threads busy.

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

    `create_ask` reads `config.DEADLINES` when the request comes, so it accepts the short one of this test. Beside the
    model call `watch_deadline` wakes up first and sends `timeout`, while the call goes on. The answer arrives within
    the grace time, the seconds a call may run on after its deadline, and `_outcome` makes the status `late` of it.
    Somebody who has watched the countdown end still gets to see the answer.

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

    Two clocks run beside the model call here. `watch_deadline` sends `timeout` at the deadline, then the time limit
    around the call in `run_ask` cuts it. No answer and no review can follow, only `done` with the reason that the app
    shows. The last query looks at the row of the call, which `finish_ask` writes for a call that was cut as for any
    other. Without the cap a model that never answers would hold the phone, and the key of the ask, for ever.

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

    The requests meet the checks of `create_ask` in their order: the deadline, the photos in `_read_photos`, then the
    session, which `precheck` reads from the database. None of them reaches the model. The size limit is put back before
    the last two cases, which need a photo that passes. The session is ended through the route the app uses, and its
    summary counts no ask: a request that was refused leaves no row.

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

    `auth` makes two users, and Alice opens a session and asks in it, which leaves a photo and a question. Bob then
    tries four routes with a token of his own that is valid, so `current_user` lets him pass: it is each query behind
    the route that has to ask whose row it is. For the photo and the practice route this holds because `harness.py` sets
    `PRACTICE_SCOPE` to `own`. With `all`, a relay shares its questions on purpose.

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

    Dora asks as often as the fake model has questions, and since it hands them out in turn, her list then holds each of
    them once. `next_question` finds the one French question with choices, and `practice_next` takes the key errors out
    before it leaves. Each attempt goes to `practice_attempt`, which lets `grade` decide, stores the row and sends the
    right answer back with the new counts. If the first step let the answer through, anybody could read it in the
    browser before choosing.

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

    The user is new, so the counts start at zero, and one ask gives them a question to answer. Both requests with one id
    reach `practice_attempt` and are graded, but `insert_attempt` writes nothing when the id is there already, and
    `practice_stats` counts the one row. The page depends on this: it sends an answer again by itself when no reply
    comes. The test also reads the table through `run`, to see that there is one row and that it has the id that was
    sent.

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

    Two new users each ask one question and then answer their own, under the same id, through `attempt`.
    `insert_attempt` leaves the row that is there as it is, whoever sends the second answer, so the other user's is
    graded but not counted. The row is read before and after and compared, its time of creation included. If the second
    answer replaced it, one user could change what another has practised.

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

        The test calls this for the owner, reads the row, then calls it for the other user and reads the row again. Both
        requests are good ones: each user answers a question of their own, so `practice_attempt` finds it and answers
        200. Only the id is already taken the second time.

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

    Erin asks once for each canned question. After each ask `run_ask` starts `embed_questions` in the background, which
    turns the text into a vector, a list of numbers that stands for its meaning. Nobody waits for that, so the search is
    repeated with short pauses until it finds something. The route embeds the words with the same `embed`, and Postgres
    compares the vectors. The fake embedding only counts words: this proves the way from the ask to the hit, not how
    well a meaning is found.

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

    Fred opens a session and asks once, which leaves rows and one photo. The test reads the name of the photo from the
    database while it is still there. `delete_session` then runs on the app's loop, as `app.purge` calls it for each old
    session. The session route answers 404 afterwards, and `get_image` hears from the photo store itself that there is
    no such photo. If only the rows went, the photo would stay for ever, with nothing left that names it.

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

    `index` in `app/main.py` sends the file as it is, without `current_user`. With a token check in front of it, nobody
    could reach the form that gives them a token. No script runs here: what the page does in a browser is the subject of
    `test_web.py`.

    Args:
        client (TestClient): The app.
    """
    page = client.get("/")
    assert page.status_code == 200 and "AskRelay" in page.text


# ------------------------------------------------------------------------------ LLM layer


def test_scan_answers_returns_the_array_as_soon_as_it_closes():
    """Nothing before the closing bracket, everything at it, and a bracket inside an answer is not taken for it.

    Code fences, prose around the object and spaces between the tokens are tolerated.

    There is no app and no model here: the test plays the stream itself and gives `scan_answers` the same reply, one
    character longer each time. In service `anthropic_stream` and `openai_stream` call it after each piece of text, and
    its first result becomes the `answer` event. A result that came later would keep the phone waiting, one that came
    too early would be half an answer. `parse_reply`, at the end, reads the whole reply once it is complete.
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

    Nothing is sent: the functions it calls only compute. `parse_profile` reads the text of a `PROFILE_*` setting,
    `profile_for` picks the profile of a deadline, and `anthropic_request` builds what `anthropic_stream` would give to
    the SDK, Anthropic's own library for its API. The first request has thinking switched off; the second has two
    photos, a note and a subject, and asks for fast mode. A wrong option would have the real API refuse every ask with
    that profile. `test_claude.py` looks at the requests again, once a relay has really sent them.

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

    The cases are in `shared/scanner_cases.json`, so one that is added there is checked in both languages without a
    change to a test. Each text is given to `scan_answers` whole, then cut at every character, as a stream might cut it.
    A part of the answers would be worse than nothing: the relay sends the first result it gets to the phone and cannot
    take it back.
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

    `openai_stream` builds its request with `openai_request` for every provider that is neither Claude nor the fake.
    Nothing is sent here: the test sets the provider as `.env` would, builds a request and looks at it. The Rust relay
    has no client for these providers and passes their asks on to Python, so on the Mac this is the only code that
    writes such a request.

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

        `Messages.stream` makes one each time the relay asks for a reply. Nothing is given out yet. `text_stream` hands
        over the chunks later, and `get_final_message` the reason why the model stopped.

        Args:
            chunks (list[str]): The text of the reply, in pieces.
            stop_reason (str): Why the model stopped.
        """
        self._chunks, self._stop = chunks, stop_reason

    async def __aenter__(self):
        """Open the stream.

        `anthropic_stream` opens every reply with `async with`, and Python calls this at that point. What it returns is
        the object whose `text_stream` is read next.

        Returns:
            _StubStream: Itself.
        """
        return self

    async def __aexit__(self, *exc):
        """Close the stream and let an error through.

        Python calls this when `anthropic_stream` leaves its `async with`: after the last chunk and the final message,
        or because of an error. The real stream would close its connection here, the stand-in has none. An error goes on
        to the `except` branches of `anthropic_stream`, which make a `Final` of those they know; any other reaches
        `run_ask`.

        Args:
            *exc (object): The error's type, value and traceback, or three None.

        Returns:
            bool: False: nothing is swallowed.
        """
        return False

    @property
    def text_stream(self):
        """The text of the reply, as it comes.

        `anthropic_stream` reads this as soon as the stream is open, and calls `scan_answers` after each chunk until it
        has the answers. So the places where the test has cut the reply decide when they go out. It is read without a
        call, as on the stream of the SDK.

        Returns:
            AsyncIterator[str]: The chunks, in order.
        """

        async def gen():
            """Give the chunks one by one.

            `anthropic_stream` takes the chunks from here one at a time, and the next one only comes when it has dealt
            with the last. When none is left, its loop ends and it asks for `get_final_message`.

            Yields:
                str: The next piece of text.
            """
            for chunk in self._chunks:
                yield chunk

        return gen()

    async def get_final_message(self):
        """The whole message, once the stream has ended.

        `anthropic_stream` awaits this once `text_stream` has ended. From the tokens named here it computes the cost,
        and it reads `stop_reason` before it parses the text.
        `test_anthropic_stream_emits_answers_before_the_reply_ends` works the same price out again from the same
        numbers.

        Returns:
            Message: The fields the relay reads: usage, model, stop_reason.
        """
        usage = type("Usage", (), {"input_tokens": 3000, "output_tokens": 400})()
        return type("Message", (), {"usage": usage, "model": "claude-opus-5-5", "stop_reason": self._stop})()


def _stub_anthropic(monkeypatch, chunks, stop_reason):
    """Put a stand-in where the relay takes its Claude client.

    The tests of `anthropic_stream` call this first. When `anthropic_stream` then asks `anthropic_client` for its
    client, it gets this stand-in, so no key is needed and nothing leaves the machine. The dictionary that comes back is
    still empty: `Messages.stream` fills it when the request is made. `monkeypatch` puts the real function back when the
    test is over.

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

            `anthropic_stream` calls this at the point where the SDK would send the request. What is recorded is exactly
            what `anthropic_request` has built, and the test looks at the model's name in it at the end.
            `anthropic_stream` opens the `_StubStream` it gets right away.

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

    The tests of `anthropic_stream` call this after `_stub_anthropic`. `asyncio.run` makes an event loop for this one
    call, so the app's loop has no part in it. In service `run_ask` reads the same generator through `stream_answer` and
    acts on each item as it comes; here the items are gathered first and looked at afterwards.

    Args:
        agen (AsyncIterator): The generator.

    Returns:
        list: Everything it gave.
    """

    async def run_it():
        """Read the generator.

        `asyncio.run` takes a coroutine and no generator, so this stands between the two. It ends when
        `anthropic_stream` has given its last item, the `Final` with the status and the cost.

        Returns:
            list: Everything it gave.
        """
        return [item async for item in agen]

    return asyncio.run(run_it())


def test_anthropic_stream_emits_answers_before_the_reply_ends(monkeypatch):
    """The answers are an event of their own, ahead of the reviews and of the cost, which need the whole reply.

    `_stub_anthropic` hands the reply over in three pieces, cut inside the answers, so `scan_answers` has to wait until
    the array closes. `_collect` then reads `anthropic_stream` to its end: the answers are its first item, which
    `run_ask` would send on at once, and the `Final` is its second. The cost in it comes from the tokens of
    `get_final_message`. That the order also holds in time, over a real connection, is shown in `test_claude.py`.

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

    Each case puts its own stand-in in place with `_stub_anthropic` and lets `_collect` read `anthropic_stream` to the
    end. The refusal has no text at all, the other reply stops in the middle of an answer. `run_ask` makes an ask
    `refused` of the first, which is final, and `failed` of the second, which the next request with its key may run
    again. If the content were read first, both would be reported as a reply that cannot be read, and the true reason
    would be lost.

    Args:
        monkeypatch (pytest.MonkeyPatch): Puts the stand-in for the Claude client in place.
    """
    profile = config.parse_profile("claude-opus-5-5@low")
    _stub_anthropic(monkeypatch, [], "refusal")
    assert _collect(llm.claude.anthropic_stream([JPEG], profile, None, None))[-1][1].status == "refused"
    _stub_anthropic(monkeypatch, ['{"answers":[{"answer":"B","confi'], "max_tokens")
    assert _collect(llm.claude.anthropic_stream([JPEG], profile, None, None))[-1][1].status == "error"


def test_fake_model_delays_can_come_from_the_note():
    """Only a note that begins with "fake:" sets the delays, and a value that is no number changes nothing.

    `fake_delays` is called directly here; in an ask `fake_stream` calls it and then sleeps as long as it says. The
    tests of the relays as processes depend on it: they cannot change a value inside another process, so they write the
    delay into the note of the ask. The Rust relay has a fake model of its own, and a test in `fake.rs` holds it to the
    same cases.
    """
    assert llm.fake.fake_delays(None) == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("fake:ttfa=0.4,review=0.1") == (0.4, 0.1)
    assert llm.fake.fake_delays("fake:ttfa=2") == (2.0, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("fake:ttfa=soon") == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)
    assert llm.fake.fake_delays("a real note, fake:ttfa=9") == (llm.fake.FAKE_TTFA_S, llm.fake.FAKE_REVIEW_S)


def test_grade_ignores_case_accents_and_punctuation():
    """Any accepted spelling is right. Another answer, another letter or nothing at all is wrong.

    `grade` is called directly, with just the fields it reads of a stored question. In service `practice_attempt` calls
    it for every answer given on the practice page, before the attempt is stored. This is a first look at the two kinds
    of question; the long table of cases is in `test_grading.py`.
    """
    blank = {"kind": "blank", "answer": "Molière", "answer_text": "Molière", "accepted": ["Jean-Baptiste Poquelin"]}
    assert (
        grading.grade(blank, "moliere")
        and grading.grade(blank, "jean baptiste POQUELIN!")
        and not grading.grade(blank, "Racine")
    )
    mcq = {"kind": "mcq", "answer": "B", "answer_text": "Canberra", "accepted": []}
    assert grading.grade(mcq, " b.") and not grading.grade(mcq, "C") and not grading.grade(mcq, "")
