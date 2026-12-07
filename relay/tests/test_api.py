"""Relay tests: fake model, fake embeddings, a test database and a test bucket.

Needs `docker compose up -d` (Postgres + S3). No network, no API spend.
"""
import asyncio
import json
import os
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

os.environ.update({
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
})

import psycopg  # noqa: E402
import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app import config, llm, main, store  # noqa: E402

JPEG = b"\xff\xd8\xff\xe0" + b"askrelay-test-image" * 8
ADMIN_DSN = "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay"


def _fresh_database() -> None:
    with psycopg.connect(ADMIN_DSN, autocommit=True) as conn:
        if not conn.execute("select 1 from pg_database where datname = 'askrelay_test'").fetchone():
            conn.execute("create database askrelay_test")
    with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
        conn.execute("drop schema public cascade; create schema public;")


@pytest.fixture(scope="session")
def client():
    _fresh_database()
    with TestClient(main.app) as test_client:
        yield test_client


def run(client, coro_fn, *args):
    """Run a store coroutine inside the app's event loop."""
    return client.portal.call(coro_fn, *args)


def auth(client, name: str) -> dict:
    user = run(client, store.upsert_user, name)
    return {"Authorization": "Bearer " + config.make_token(user["id"], user["token_version"])}


def new_session(client, headers) -> str:
    resp = client.post("/v1/sessions", headers=headers, json={"device_label": "pytest"})
    assert resp.status_code == 201, resp.text
    return resp.json()["session_id"]


def ask(client, headers, session_id, *, key=None, deadline=10, images=1, payload=JPEG, name="q.jpg", mime="image/jpeg"):
    files = [("images", (name, payload, mime)) for _ in range(images)]
    return client.post(
        f"/v1/sessions/{session_id}/asks",
        headers={**headers, "Idempotency-Key": str(key or uuid.uuid4()), "X-Client-Prep-Ms": "41"},
        data={"deadline_s": str(deadline)},
        files=files,
    )


def events(resp) -> list[tuple[str, dict]]:
    out, name = [], None
    for line in resp.text.splitlines():
        if line.startswith("event: "):
            name = line[7:]
        elif line.startswith("data: "):
            out.append((name, json.loads(line[6:])))
    return out


def llm_calls(client, ask_id: str) -> int:
    rows = run(client, store._all, "select count(*) as n from llm_calls where ask_id = %s", (ask_id,))
    return rows[0]["n"]


# ---------------------------------------------------------------------------------- auth


def test_auth_fails_closed(client):
    assert client.post("/v1/sessions", json={"device_label": "x"}).status_code == 401
    headers = auth(client, "alice")
    forged = headers["Authorization"][:-4] + "0000"
    assert client.post("/v1/sessions", headers={"Authorization": forged}, json={"device_label": "x"}).status_code == 401
    unknown = {"Authorization": "Bearer " + config.make_token(uuid.uuid4(), 1)}
    assert client.post("/v1/sessions", headers=unknown, json={"device_label": "x"}).status_code == 401
    assert client.post("/v1/sessions", headers=headers, json={"device_label": "x"}).status_code == 201
    assert client.get("/healthz").json() == {"ok": True, "name": config.RELAY_NAME, "kind": "mac"}


def test_revoked_token_is_rejected(client):
    headers = auth(client, "carol")
    assert client.get("/v1/sessions", headers=headers).status_code == 200
    run(client, store.revoke_user, "carol")
    main._user_cache.clear()
    assert client.get("/v1/sessions", headers=headers).status_code == 401


# --------------------------------------------------------------------------- the ask path


def test_ask_streams_answer_first_and_stores_everything(client):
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
    row = run(client, store._one, "select images, client_prep_ms, pre_model_us, overhead_ms from asks where id = %s",
              (done["ask_id"],))
    assert row["client_prep_ms"] == 41
    assert row["pre_model_us"] >= row["overhead_ms"] * 1000  # the whole path contains the handler's part
    assert run(client, store.get_image, row["images"][0]["key"]) == JPEG  # the photo is in S3
    image = client.get(f"/v1/questions/{question['id']}/image", headers=headers)
    assert image.status_code == 200 and image.content == JPEG


def test_photo_upload_starts_after_the_answer(client, monkeypatch):
    monkeypatch.setattr(llm, "FAKE_TTFA_S", 0.3)
    started, real = [], store.put_images

    async def recording(*args):
        started.append(time.perf_counter())
        return await real(*args)

    monkeypatch.setattr(store, "put_images", recording)
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    t0 = time.perf_counter()
    done = events(ask(client, headers, session_id))[-1][1]
    assert done["status"] == "answered" and len(started) == 1
    assert started[0] - t0 >= 0.3  # not beside the model call: once the answer is out
    row = run(client, store._one, "select images from asks where id = %s", (done["ask_id"],))
    assert run(client, store.get_image, row["images"][0]["key"]) == JPEG  # and stored before `done`


def test_retry_with_same_key_replays_without_a_second_model_call(client):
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
    monkeypatch.setattr(llm, "FAKE_TTFA_S", 0.4)
    headers = auth(client, "alice")
    session_id = new_session(client, headers)
    key = uuid.uuid4()
    with ThreadPoolExecutor(2) as threads:
        results = list(threads.map(lambda _: events(ask(client, headers, session_id, key=key)), range(2)))
    ids = {result[-1][1]["ask_id"] for result in results}
    assert len(ids) == 1 and all(result[-1][0] == "done" for result in results)
    assert llm_calls(client, ids.pop()) == 1


def test_slow_model_times_out_then_answers_late(client, monkeypatch):
    monkeypatch.setattr(config, "DEADLINES", (0.2, 5, 10, 30, 60))
    monkeypatch.setattr(llm, "FAKE_TTFA_S", 0.5)
    headers = auth(client, "alice")
    got = events(ask(client, headers, new_session(client, headers), deadline=0.2))
    assert [name for name, _ in got] == ["accepted", "timeout", "answer", "review", "done"]
    assert got[2][1]["late"] is True and got[-1][1]["status"] == "late"


def test_no_reply_before_the_hard_cap_fails(client, monkeypatch):
    monkeypatch.setattr(config, "DEADLINES", (0.1, 5, 10, 30, 60))
    monkeypatch.setattr(config, "GRACE", 0.2)
    monkeypatch.setattr(llm, "FAKE_TTFA_S", 2.0)
    headers = auth(client, "alice")
    got = events(ask(client, headers, new_session(client, headers), deadline=0.1))
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    assert got[-1][1]["status"] == "failed" and got[-1][1]["issues"]
    status = run(client, store._one, "select status from llm_calls where ask_id = %s", (got[-1][1]["ask_id"],))
    assert status["status"] == "timeout"  # every attempt leaves an llm_calls row


def test_validation_and_session_state(client, monkeypatch):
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
    alice, bob = auth(client, "alice"), auth(client, "bob")
    session_id = new_session(client, alice)
    done = events(ask(client, alice, session_id))[-1][1]
    question_id = client.get(f"/v1/sessions/{session_id}", headers=alice).json()["asks"][0]["questions"][0]["id"]
    assert client.get(f"/v1/sessions/{session_id}", headers=bob).status_code == 404
    assert ask(client, bob, session_id).status_code == 404
    assert client.get(f"/v1/questions/{question_id}/image", headers=bob).status_code == 404
    assert client.post("/v1/practice/attempts", headers=bob,
                       json={"question_id": question_id, "given": "A"}).status_code == 404
    assert done["status"] == "answered"


# --------------------------------------------------------------------- practice and search


def test_practice_hides_answers_and_grades(client):
    headers = auth(client, "dora")
    session_id = new_session(client, headers)
    for _ in range(len(llm._FAKE_BANK)):  # one of each canned question
        ask(client, headers, session_id)
    stored = {q["question_text"]: q for q in client.get("/v1/questions", headers=headers).json()}
    mcq = stored["Quelle est la capitale de l'Australie ?"]
    blank = stored["« Le Malade imaginaire » a été écrit par ___."]

    nxt = client.get("/v1/practice/next?lang=fr&kind=mcq", headers=headers).json()
    assert nxt["question"]["id"] == mcq["id"] and nxt["stats"]["attempts"] == 0
    assert "answer" not in nxt["question"] and all(set(c) == {"label", "text"} for c in nxt["question"]["choices"])

    wrong = client.post("/v1/practice/attempts", headers=headers,
                        json={"question_id": mcq["id"], "given": "a", "elapsed_ms": 1200, "deadline_s": 10}).json()
    assert wrong["correct"] is False and wrong["answer"] == "B"
    assert wrong["key_error"] == "plus grande ville, pas la capitale"
    right = client.post("/v1/practice/attempts", headers=headers, json={"question_id": mcq["id"], "given": "B"}).json()
    assert right["correct"] is True and right["key_error"] == "" and right["stats"]["attempts"] == 2
    assert right["stats"]["accuracy"] == 0.5

    accent = client.post("/v1/practice/attempts", headers=headers,
                         json={"question_id": blank["id"], "given": "  MOLIERE. "}).json()
    assert accent["correct"] is True
    timeout = client.post("/v1/practice/attempts", headers=headers, json={"question_id": blank["id"], "given": ""}).json()
    assert timeout["correct"] is False and timeout["answer_text"] == "Molière"
    assert client.get("/v1/practice/next?lang=en&kind=blank", headers=headers).json()["question"]["lang"] == "en"


def test_semantic_search_finds_the_question(client):
    headers = auth(client, "erin")
    session_id = new_session(client, headers)
    for _ in range(len(llm._FAKE_BANK)):
        ask(client, headers, session_id)
    hits = []
    for _ in range(40):  # embeddings are filled in the background
        hits = client.get("/v1/search", headers=headers, params={"q": "capitale de l'Australie", "k": 3}).json()
        if hits:
            break
        time.sleep(0.05)
    assert hits and "Australie" in hits[0]["question_text"] and hits[0]["similarity"] > 0.5


def test_purge_removes_rows_and_photos(client):
    headers = auth(client, "fred")
    session_id = new_session(client, headers)
    done = events(ask(client, headers, session_id))[-1][1]
    key = run(client, store._one, "select images from asks where id = %s", (done["ask_id"],))["images"][0]["key"]
    run(client, store.delete_session, uuid.UUID(session_id))
    assert client.get(f"/v1/sessions/{session_id}", headers=headers).status_code == 404
    with pytest.raises(Exception):
        run(client, store.get_image, key)


def test_web_page_is_served(client):
    page = client.get("/")
    assert page.status_code == 200 and "AskRelay" in page.text


# ------------------------------------------------------------------------------ LLM layer


def test_scan_answers_returns_the_array_as_soon_as_it_closes():
    reply = '{"answers":[{"answer":"B","confidence":0.9},{"answer":"x ] y","confidence":1}],"reviews":[{"kind":"mcq"}'
    close = reply.index("],") + 1
    assert all(llm.scan_answers(reply[:i]) is None for i in range(close))
    assert llm.scan_answers(reply[:close]) == [{"answer": "B", "confidence": 0.9}, {"answer": "x ] y", "confidence": 1}]
    assert llm.scan_answers('```json\n{ "issues": [], "answers" : [ ] ,') == []
    assert llm.parse_reply('Sure!\n```json\n{"answers": [], "reviews": [], "issues": ["blurry"]}\n```')["issues"] == ["blurry"]


def test_profiles_and_anthropic_request_shape(monkeypatch):
    assert config.parse_profile("claude-opus-5-5@low+fast") == config.Profile("claude-opus-5-5", "low", True)
    assert config.parse_profile("meta/llama-vision:free") == config.Profile("meta/llama-vision:free", None, False)
    assert config.profile_for(5) == config.PROFILES[5] and config.profile_for(7) == config.PROFILES[10]
    monkeypatch.setattr(config, "STRUCTURED", "schema")

    haiku = llm.anthropic_request([JPEG], config.parse_profile("claude-haiku-5-5@off"), None, None)
    assert haiku["thinking"] == {"type": "disabled"} and haiku["output_config"]["effort"] == "low"
    assert "fallbacks" not in haiku and "betas" not in haiku  # Haiku 5.5 has no server-side fallback

    opus = llm.anthropic_request([JPEG, JPEG], config.parse_profile("claude-opus-5-5@medium+fast"), "note", "histoire")
    assert opus["fallbacks"] == "default" and opus["betas"] == ["server-side-fallback-2026-07-01"]
    assert opus["speed"] == "fast" and "thinking" not in opus and opus["output_config"]["effort"] == "medium"
    assert opus["output_config"]["format"] == {"type": "json_schema", "schema": llm.ANSWER_SCHEMA}
    assert not {"temperature", "top_p", "top_k"} & set(opus)
    blocks = opus["messages"][0]["content"]
    assert [b["type"] for b in blocks] == ["text", "image", "text", "image", "text"] and blocks[-1]["text"] == "note"
    assert "Subject: histoire." in opus["system"] and opus["messages"][-1]["role"] == "user"  # no prefill


def test_scanner_cases_shared_with_the_rust_relay():
    # The same file as scanner_agrees_with_the_python_relay_on_the_shared_cases in relay-rs/src/llm.rs.
    cases = json.loads((config.ROOT / "shared" / "scanner_cases.json").read_text(encoding="utf-8"))
    assert len(cases) >= 16
    for case in cases:
        text, expected = case["text"], case["answers"]
        assert llm.scan_answers(text) == expected, case["name"]
        # On the way there: nothing yet, or the final answers. Never a part of them.
        assert all(llm.scan_answers(text[:cut]) in (None, expected) for cut in range(len(text))), case["name"]


def test_openai_compatible_request_shape(monkeypatch):
    monkeypatch.setattr(config, "PROVIDER", "agent")
    monkeypatch.setattr(config, "STRUCTURED", "prompt")
    agent = llm.openai_request([JPEG], config.Profile("hermes-agent"), None, None)
    assert "response_format" not in agent and "stream_options" not in agent and "reasoning_effort" not in agent
    assert '"answers"' in agent["messages"][0]["content"]  # the schema travels in the prompt
    assert agent["messages"][1]["content"][1]["image_url"]["url"].startswith("data:image/jpeg;base64,")

    monkeypatch.setattr(config, "PROVIDER", "xai")
    monkeypatch.setattr(config, "STRUCTURED", "schema")
    grok = llm.openai_request([JPEG], config.parse_profile("some-model@high"), None, None)
    assert grok["response_format"]["json_schema"]["strict"] is True and grok["reasoning_effort"] == "high"
    assert grok["stream"] is True and grok["stream_options"] == {"include_usage": True}


class _StubStream:
    def __init__(self, chunks, stop_reason):
        self._chunks, self._stop = chunks, stop_reason

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False

    @property
    def text_stream(self):
        async def gen():
            for chunk in self._chunks:
                yield chunk
        return gen()

    async def get_final_message(self):
        usage = type("Usage", (), {"input_tokens": 3000, "output_tokens": 400})()
        return type("Message", (), {"usage": usage, "model": "claude-opus-5-5", "stop_reason": self._stop})()


def _stub_anthropic(monkeypatch, chunks, stop_reason):
    seen = {}

    class Messages:
        def stream(self, **kwargs):
            seen.update(kwargs)
            return _StubStream(chunks, stop_reason)

    stub = type("Client", (), {"beta": type("Beta", (), {"messages": Messages()})()})()
    monkeypatch.setattr(llm, "anthropic_client", lambda: stub)
    return seen


def _collect(agen):
    async def run_it():
        return [item async for item in agen]
    return asyncio.run(run_it())


def test_anthropic_stream_emits_answers_before_the_reply_ends(monkeypatch):
    reply = json.dumps({"answers": [{"answer": "B", "confidence": 0.9}], "reviews": [{"kind": "mcq"}], "issues": []})
    seen = _stub_anthropic(monkeypatch, [reply[:20], reply[20:45], reply[45:]], "end_turn")
    out = _collect(llm._anthropic_stream([JPEG], config.parse_profile("claude-opus-5-5@low"), None, None))
    assert out[0] == ("answers", [{"answer": "B", "confidence": 0.9}])
    final = out[1][1]
    assert final.status == "ok" and final.data["reviews"] == [{"kind": "mcq"}]
    assert final.cost_usd == pytest.approx((3000 * 4 + 400 * 20) / 1e6) and seen["model"] == "claude-opus-5-5"


def test_anthropic_refusal_and_truncation_are_not_read_as_answers(monkeypatch):
    profile = config.parse_profile("claude-opus-5-5@low")
    _stub_anthropic(monkeypatch, [], "refusal")
    assert _collect(llm._anthropic_stream([JPEG], profile, None, None))[-1][1].status == "refused"
    _stub_anthropic(monkeypatch, ['{"answers":[{"answer":"B","confi'], "max_tokens")
    assert _collect(llm._anthropic_stream([JPEG], profile, None, None))[-1][1].status == "error"


def test_fake_model_delays_can_come_from_the_note():
    assert llm.fake_delays(None) == (llm.FAKE_TTFA_S, llm.FAKE_REVIEW_S)
    assert llm.fake_delays("fake:ttfa=0.4,review=0.1") == (0.4, 0.1)
    assert llm.fake_delays("fake:ttfa=2") == (2.0, llm.FAKE_REVIEW_S)
    assert llm.fake_delays("fake:ttfa=soon") == (llm.FAKE_TTFA_S, llm.FAKE_REVIEW_S)
    assert llm.fake_delays("a real note, fake:ttfa=9") == (llm.FAKE_TTFA_S, llm.FAKE_REVIEW_S)


def test_grade_ignores_case_accents_and_punctuation():
    blank = {"kind": "blank", "answer": "Molière", "answer_text": "Molière", "accepted": ["Jean-Baptiste Poquelin"]}
    assert main.grade(blank, "moliere") and main.grade(blank, "jean baptiste POQUELIN!") and not main.grade(blank, "Racine")
    mcq = {"kind": "mcq", "answer": "B", "answer_text": "Canberra", "accepted": []}
    assert main.grade(mcq, " b.") and not main.grade(mcq, "C") and not main.grade(mcq, "")
