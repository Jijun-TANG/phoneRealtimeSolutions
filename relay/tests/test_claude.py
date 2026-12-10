"""Both relays against a stand-in for the Messages API. No real model is called, nothing is billed.

A local server plays the provider: it records what each relay sends and replies with the streams
and errors the real API documents. The Python relay (official SDK) and the Rust relay (request
built by hand) are then held to the same results, and the Rust request to the SDK's request.

What this cannot show: that the real API accepts these requests. It has never been called.
"""
import base64
import json
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import httpx
import pytest

from test_contract import JPEG, ROOT, RUST_RELAY, _schema, ask, db, events, start_relay, stop_relay, token

KEY = "stub-key-not-a-real-one"
SCHEMA_TEXT = (ROOT / "shared" / "answer_schema.json").read_text(encoding="utf-8")
PROMPT = (ROOT / "shared" / "system_prompt.txt").read_text(encoding="utf-8").strip()
ANSWERS = '{"answers": [{"answer": "B", "confidence": 0.9}]'
REVIEWS = (', "reviews": [{"kind": "mcq", "lang": "fr", "question_text": "Quelle est la capitale de l\'Australie ?", '
           '"choices": [{"label": "A", "text": "Sydney", "key_error": "plus grande ville"}, '
           '{"label": "B", "text": "Canberra", "key_error": ""}], "answer_text": "Canberra", "accepted": [], '
           '"explanation": "Canberra est la capitale fédérale."}], "issues": []}')


def _started(model: str) -> dict:
    return {"type": "message_start", "message": {
        "id": "msg_stub", "type": "message", "role": "assistant", "model": model, "content": [],
        "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 1200, "output_tokens": 1}}}


HOLD = object()  # between the pieces of a text block: wait here until the test has the relay's `answer` event
HOLD_S = 8.0  # and no longer: a relay that keeps the answer back gets its reviews then, and the test says so


def _text(index: int, *pieces) -> list:
    """A text block. A number between the pieces is a pause, in seconds. HOLD is a wait for the test."""
    out: list = [{"type": "content_block_start", "index": index, "content_block": {"type": "text", "text": ""}}]
    for piece in pieces:
        out.append(piece if isinstance(piece, float) or piece is HOLD else
                   {"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": piece}})
    return [*out, {"type": "content_block_stop", "index": index}]


def _stopped(reason: str, details: dict | None = None) -> list:
    delta = {"stop_reason": reason, "stop_sequence": None} | ({"stop_details": details} if details else {})
    return [{"type": "message_delta", "delta": delta, "usage": {"output_tokens": 300}}, {"type": "message_stop"}]


def stream_for(note: str, model: str) -> list:
    """The events of one reply. The ask's note picks the case."""
    if note.startswith("stub:refusal"):
        return [_started(model), *_stopped("refusal", {"type": "refusal", "category": "cyber", "explanation": "declined"})]
    if note.startswith("stub:max_tokens"):
        return [_started(model), *_text(0, ANSWERS, REVIEWS[:80]), *_stopped("max_tokens")]
    if note.startswith("stub:garbage"):
        return [_started(model), *_text(0, "I cannot read this photo, sorry."), *_stopped("end_turn")]
    if note.startswith("stub:overloaded"):  # the answers are out, then the stream reports an error
        return [_started(model), *_text(0, ANSWERS)[:-1],
                {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}}]
    if note.startswith("stub:silent"):  # the stream opens, then nothing comes
        return [_started(model), 8.0]
    if note.startswith("stub:fallback"):  # another model serves: the stream already opens on it
        return [_started("claude-opus-4-8"), *_text(0, ANSWERS, REVIEWS), *_stopped("end_turn")]
    thinking = [  # what a thinking model sends before its text: never read, never stored
        {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "c3R1Yg=="}},
        {"type": "content_block_stop", "index": 0},
    ]
    # The answers in three pieces, then the reviews: the answer must not wait for them. With
    # "stub:held" the reviews are kept back until the test has seen the answer leave the relay
    # (no clock decides the order); otherwise a pause stands between the two.
    gap = HOLD if note.startswith("stub:held") else 0.4
    return [_started(model), {"type": "ping"}, *thinking,
            *_text(1, ANSWERS[:9], ANSWERS[9:31], ANSWERS[31:], gap, REVIEWS[:120], REVIEWS[120:]), *_stopped("end_turn")]


ERRORS = {  # note -> (HTTP status, error type, message)
    "stub:429": (429, "rate_limit_error", "stub: slow down"),
    "stub:400": (400, "invalid_request_error", "stub: no such option"),
    "stub:529": (529, "overloaded_error", "stub: overloaded"),
}


class Provider(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    seen: list[dict] = []  # every request: {"who", "method", "path", "headers", "body"}
    answer_out = threading.Event()  # set by a test once the relay's `answer` event has reached it
    released: list[bool] = []  # one entry per HOLD: True when the answer released it, False when HOLD_S ran out

    def log_message(self, *_):
        pass

    def _record(self, body=None) -> str:
        _, who, path = self.path.split("/", 2)  # each relay gets its own base URL: /python or /rust
        Provider.seen.append({"who": who, "method": self.command, "path": "/" + path,
                              "headers": {name.lower(): value for name, value in self.headers.items()}, "body": body})
        return who

    def _json(self, status: int, payload: dict) -> None:
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # GET /v1/models?limit=1: how both relays open the connection
        self._record()
        self._json(200, {"data": [], "has_more": False, "first_id": None, "last_id": None})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self._record(body)
        note = body["messages"][-1]["content"][-1]["text"]
        if note.startswith("stub:hangup"):  # the connection drops before any reply
            self.close_connection = True
            return
        if note[:8] in ERRORS:
            status, kind, message = ERRORS[note[:8]]
            return self._json(status, {"type": "error", "error": {"type": kind, "message": message}, "request_id": "req_stub"})
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("connection", "close")  # the body ends when the connection does
        self.end_headers()
        try:
            for event in stream_for(note, body["model"]):
                if isinstance(event, float):
                    time.sleep(event)
                    continue
                if event is HOLD:
                    Provider.released.append(Provider.answer_out.wait(HOLD_S))
                    continue
                self.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())
                self.wfile.flush()
        except OSError:
            pass  # the relay gave up on this call and closed the connection
        self.close_connection = True


def sent(who: str, method: str = "POST") -> list[dict]:
    return [request for request in Provider.seen if request["who"] == who and request["method"] == method]


@pytest.fixture(scope="module")
def relays():
    _schema()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    started = {}
    try:
        for kind in ["python"] + (["rust"] if RUST_RELAY.exists() else []):
            started[kind] = start_relay(kind, {
                "LLM_PROVIDER": "anthropic", "ANTHROPIC_API_KEY": KEY, "LLM_WARM": "connection",
                "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}/{kind}",  # never the real API
            })
        yield started
    finally:
        for relay in started.values():
            stop_relay(relay)
        server.shutdown()


@pytest.fixture(params=["python", "rust"])
def relay(request, relays):
    if request.param not in relays:
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    return relays[request.param]


def new_session(relay, headers, subject=None) -> str:
    response = httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={"device_label": "claude", "subject": subject})
    assert response.status_code == 201, response.text
    assert response.json()["provider"] == "anthropic"
    assert response.json()["profiles"] == {"5": "claude-haiku-5-5@off", "10": "claude-opus-5-5@low",
                                           "30": "claude-opus-5-5@medium", "60": "claude-opus-5-5@high"}
    return response.json()["session_id"]


def call(ask_id: str) -> list[tuple]:
    """The llm_calls rows of an ask: every attempt leaves one."""
    return db("select provider, model, effort, status, input_tokens, output_tokens, cost_usd::float8, error "
              "from llm_calls where ask_id = %s", (ask_id,))


# --------------------------------------------------------------------------------- the reply


def ask_and_watch(relay, headers, session_id, *, note: str, on_event) -> list[tuple[str, dict]]:
    """An ask read as it streams: `on_event(name)` runs the moment each event reaches this test."""
    got, name = [], None
    with httpx.stream("POST", f"{relay.base}/v1/sessions/{session_id}/asks", timeout=60,
                      headers={**headers, "Idempotency-Key": str(uuid.uuid4())}, data={"deadline_s": "10", "note": note},
                      files=[("images", ("q.jpg", JPEG, "image/jpeg"))]) as response:
        assert response.status_code == 200, response.read()
        for line in response.iter_lines():
            if line.startswith("event: "):
                name = line[7:]
            elif line.startswith("data: "):
                got.append((name, json.loads(line[6:])))
                on_event(name)
    return got


def test_answers_go_out_before_the_reviews_and_usage_is_stored(relay):
    headers = token("claude-alice")
    # No clock in this proof. The stand-in sends the answers, then keeps the reviews back until
    # this test holds the relay's `answer` event (or HOLD_S passes). A relay that waited for the
    # reviews before answering could only get them from the timeout: `released` would say False.
    Provider.answer_out.clear()
    Provider.released.clear()
    got = ask_and_watch(relay, headers, new_session(relay, headers), note="stub:held",
                        on_event=lambda name: Provider.answer_out.set() if name == "answer" else None)
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    assert Provider.released == [True]  # the reviews left the provider only after the answer had left the relay
    accepted, answer, review, done = (data for _, data in got)
    assert accepted["model"] == "claude-opus-5-5" and done["model"] == "claude-opus-5-5" and done["status"] == "answered"
    assert answer["answers"] == [{"index": 1, "answer": "B", "confidence": 0.9}]
    assert review["questions"][0]["answer_text"] == "Canberra" and review["questions"][0]["choices"][0]["key_error"] == "plus grande ville"
    assert done["ttfa_ms"] <= done["total_ms"] and done["ttfa_ms"] < HOLD_S * 1000
    assert call(done["ask_id"]) == [("anthropic", "claude-opus-5-5", "low", "ok", 1200, 300, pytest.approx(0.0108), None)]

    haiku = events(ask(relay, headers, new_session(relay, headers), deadline=5))[-1][1]
    assert haiku["status"] == "answered" and haiku["model"] == "claude-haiku-5-5"
    assert call(haiku["ask_id"]) == [("anthropic", "claude-haiku-5-5", "off", "ok", 1200, 300, pytest.approx(0.00027), None)]


@pytest.mark.parametrize("note, status, call_status, issue, names", [
    ("stub:refusal", "refused", "refused", "the model declined this request", ["accepted", "done"]),
    ("stub:max_tokens", "failed", "error", "reply truncated (max_tokens)", ["accepted", "answer", "done"]),
    ("stub:garbage", "failed", "error", "unparseable reply (no JSON object in the reply): I cannot read", ["accepted", "done"]),
    ("stub:overloaded", "failed", "error", "", ["accepted", "answer", "done"]),
    ("stub:429", "failed", "error", "rate limited (429)", ["accepted", "done"]),
    ("stub:400", "failed", "error", "provider error 400", ["accepted", "done"]),
    ("stub:529", "failed", "error", "provider error 529", ["accepted", "done"]),
    ("stub:hangup", "failed", "error", "cannot reach the provider", ["accepted", "done"]),
])
def test_refusals_cut_replies_and_provider_errors(relay, note, status, call_status, issue, names):
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=10, note=note))
    done = got[-1][1]
    assert [name for name, _ in got] == names  # an answer already sent stays sent; no review follows a failure
    assert done["status"] == status and len(done["issues"]) == 1 and done["issues"][0].startswith(issue)
    if note in ERRORS and note != "stub:429":
        assert ERRORS[note][2] in done["issues"][0]  # the provider's own message is kept for the reader
    (provider, _, _, stored_status, *_, error), = call(done["ask_id"])  # one row, whatever happened
    assert (provider, stored_status, error) == ("anthropic", call_status, done["issues"][0])
    assert db("select status from asks where id = %s", (done["ask_id"],)) == [(status,)]


def test_a_provider_that_goes_silent_is_cut_at_the_hard_cap(relay):
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=5, note="stub:silent"))  # the cap is 5 + 1 s
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    done = got[-1][1]
    assert done["status"] == "failed" and done["ttfa_ms"] is None and 5900 < done["total_ms"] < 7500
    (_, _, _, status, *_, error), = call(done["ask_id"])
    assert status == "timeout" and error == "no reply within 6 s"


def test_the_model_that_served_is_the_one_stored(relay):
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=10, note="stub:fallback"))
    assert got[0][1]["model"] == "claude-opus-5-5" and got[-1][1]["model"] == "claude-opus-4-8"
    (_, model, *_, cost, _), = call(got[-1][1]["ask_id"])
    assert model == "claude-opus-4-8" and cost == pytest.approx(0.0135)  # at the price of the model that served
    assert db("select model from asks where id = %s", (got[-1][1]["ask_id"],)) == [("claude-opus-4-8",)]


# ------------------------------------------------------------------------------- the request

_shapes: dict[str, tuple[dict, dict]] = {}


def shapes(relay) -> tuple[dict, dict]:
    """What the provider received for a 5 s ask (one photo) and a 10 s ask (two photos, a note)."""
    if relay.kind not in _shapes:
        headers = token("claude-alice")
        session_id = new_session(relay, headers, subject="histoire")
        events(ask(relay, headers, session_id, deadline=5))
        events(ask(relay, headers, session_id, deadline=10, images=2, note="stub:ok, deux pages"))
        _shapes[relay.kind] = tuple(sent(relay.kind)[-2:])
    return _shapes[relay.kind]


def test_the_request_follows_the_claude_api_rules(relay):
    haiku, opus = shapes(relay)
    for request in (haiku, opus):
        body, headers = request["body"], request["headers"]
        assert request["path"].startswith("/v1/messages")
        assert KEY in (headers.get("x-api-key"), headers.get("authorization", "")[7:])
        assert body["max_tokens"] == 16000 and body["stream"] is True
        assert not {"temperature", "top_p", "top_k", "budget_tokens"} & set(json.dumps(body).replace('"', " ").split())
        assert [message["role"] for message in body["messages"]] == ["user"]  # one single turn, no prefill
        assert body["system"].startswith(PROMPT) and body["system"].endswith("Subject: histoire.")
        # The schema is the one in shared/, in the order it is written there: answers first.
        assert body["output_config"]["format"]["type"] == "json_schema"
        assert json.dumps(body["output_config"]["format"]["schema"]) == json.dumps(json.loads(SCHEMA_TEXT))
    photo = {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": base64.b64encode(JPEG).decode()}}

    assert haiku["body"]["model"] == "claude-haiku-5-5" and haiku["body"]["output_config"]["effort"] == "low"
    assert haiku["body"]["thinking"] == {"type": "disabled"}  # only the @off profile turns thinking off
    assert "fallbacks" not in haiku["body"] and "anthropic-beta" not in haiku["headers"]  # Haiku 5.5 has no fallback
    assert haiku["body"]["messages"][0]["content"] == [photo, {"type": "text", "text": "Answer the question(s) in the photo."}]

    assert opus["body"]["model"] == "claude-opus-5-5" and opus["body"]["output_config"]["effort"] == "low"
    assert "thinking" not in opus["body"]  # Opus 5.5 rejects disabled thinking: the effort is what is lowered
    assert opus["body"]["fallbacks"] == "default" and opus["headers"]["anthropic-beta"] == "server-side-fallback-2026-07-01"
    assert opus["body"]["messages"][0]["content"] == [
        {"type": "text", "text": "Page 1"}, photo, {"type": "text", "text": "Page 2"}, photo,
        {"type": "text", "text": "stub:ok, deux pages"}]


def test_the_rust_relay_sends_what_the_official_sdk_sends(relays):
    if "rust" not in relays:
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    python_sent, rust_sent = shapes(relays["python"]), shapes(relays["rust"])
    assert len(python_sent) == len(rust_sent) == 2
    for python, rust in zip(python_sent, rust_sent):
        assert rust["body"] == python["body"]
        assert list(rust["body"]["output_config"]["format"]["schema"]["properties"]) == ["answers", "reviews", "issues"]
        for header in ("anthropic-version", "anthropic-beta", "content-type"):
            assert rust["headers"].get(header) == python["headers"].get(header), header


def test_warm_opens_the_provider_connection(relay):
    headers = token("claude-alice")
    assert httpx.post(f"{relay.base}/v1/warm", headers=headers).status_code == 204
    for _ in range(40):  # at startup or just now: at most one attempt every 20 s
        if sent(relay.kind, "GET"):
            break
        time.sleep(0.05)
    opened = sent(relay.kind, "GET")
    assert opened and opened[0]["path"] == "/v1/models?limit=1"
    assert KEY in (opened[0]["headers"].get("x-api-key"), opened[0]["headers"].get("authorization", "")[7:])


def test_logs_carry_ids_and_timings_never_content(relay):
    headers = token("claude-alice")
    note = "stub:ok une note très reconnaissable"
    done = events(ask(relay, headers, new_session(relay, headers, subject="géographie secrète"), deadline=10, note=note))[-1][1]
    for _ in range(40):
        log = relay.log.read_text()
        if f"ask={done['ask_id']}" in log:
            break
        time.sleep(0.05)
    line = next(line for line in log.splitlines() if f"ask={done['ask_id']}" in line)
    assert "user=claude-alice" in line and "model=claude-opus-5-5" in line and "status=answered" in line
    for secret in (KEY, note, "reconnaissable", "secrète", "Canberra", "capitale", "Sydney", base64.b64encode(JPEG).decode()[:24],
                   headers["Authorization"][7:]):
        assert secret not in log, secret
