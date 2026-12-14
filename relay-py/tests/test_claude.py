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

from harness import JPEG, ROOT, RUST_RELAY, ask, db, ensure_schema, events, start_relay, stop_relay, token

KEY = "stub-key-not-a-real-one"
SCHEMA_TEXT = (ROOT / "shared" / "answer_schema.json").read_text(encoding="utf-8")
PROMPT = (ROOT / "shared" / "system_prompt.txt").read_text(encoding="utf-8").strip()
ANSWERS = '{"answers": [{"answer": "B", "confidence": 0.9}]'
REVIEWS = (
    ', "reviews": [{"kind": "mcq", "lang": "fr", "question_text": "Quelle est la capitale de l\'Australie ?", '
    '"choices": [{"label": "A", "text": "Sydney", "key_error": "plus grande ville"}, '
    '{"label": "B", "text": "Canberra", "key_error": ""}], "answer_text": "Canberra", "accepted": [], '
    '"explanation": "Canberra est la capitale fédérale."}], "issues": []}'
)


def _started(model: str) -> dict:
    """The event that opens a reply.

    Args:
        model (str): The model that serves it.

    Returns:
        dict: A message_start event.
    """
    return {
        "type": "message_start",
        "message": {
            "id": "msg_stub",
            "type": "message",
            "role": "assistant",
            "model": model,
            "content": [],
            "stop_reason": None,
            "stop_sequence": None,
            "usage": {"input_tokens": 1200, "output_tokens": 1},
        },
    }


HOLD = object()  # between the pieces of a text block: wait here until the test has the relay's `answer` event
HOLD_S = 8.0  # and no longer: a relay that keeps the answer back gets its reviews then, and the test says so


def _text(index: int, *pieces) -> list:
    """One block of text, cut into pieces.

    Args:
        index (int): Its place among the blocks of the reply.
        *pieces (str | float | object): The text. A float between the pieces is a pause in seconds,
            HOLD is a wait for the test.

    Returns:
        list: The events of the block, the pauses and HOLD where they stood.
    """
    out: list = [{"type": "content_block_start", "index": index, "content_block": {"type": "text", "text": ""}}]
    for piece in pieces:
        out.append(
            piece
            if isinstance(piece, float) or piece is HOLD
            else {"type": "content_block_delta", "index": index, "delta": {"type": "text_delta", "text": piece}}
        )
    return [*out, {"type": "content_block_stop", "index": index}]


def _stopped(reason: str, details: dict | None = None) -> list:
    """The two events that end a reply.

    Args:
        reason (str): The stop_reason.
        details (dict | None): The stop_details the API adds to a refusal.

    Returns:
        list: A message_delta and a message_stop.
    """
    delta = {"stop_reason": reason, "stop_sequence": None} | ({"stop_details": details} if details else {})
    return [{"type": "message_delta", "delta": delta, "usage": {"output_tokens": 300}}, {"type": "message_stop"}]


def stream_for(note: str, model: str) -> list:
    """The events of one reply. The ask's note picks the case.

    Args:
        note (str): What the ask said: "stub:refusal", "stub:silent"… Any other note gets a good reply.
        model (str): The model the relay asked for.

    Returns:
        list: The events, with a float for a pause in seconds and HOLD for a wait on the test.
    """
    if note.startswith("stub:refusal"):
        return [
            _started(model),
            *_stopped("refusal", {"type": "refusal", "category": "cyber", "explanation": "declined"}),
        ]
    if note.startswith("stub:max_tokens"):
        return [_started(model), *_text(0, ANSWERS, REVIEWS[:80]), *_stopped("max_tokens")]
    if note.startswith("stub:garbage"):
        return [_started(model), *_text(0, "I cannot read this photo, sorry."), *_stopped("end_turn")]
    if note.startswith("stub:overloaded"):  # the answers are out, then the stream reports an error
        return [
            _started(model),
            *_text(0, ANSWERS)[:-1],
            {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}},
        ]
    if note.startswith("stub:silent"):  # the stream opens, then nothing comes
        return [_started(model), 8.0]
    if note.startswith("stub:fallback"):  # another model serves: the stream already opens on it
        return [_started("claude-opus-4-8"), *_text(0, ANSWERS, REVIEWS), *_stopped("end_turn")]
    thinking = [  # what a thinking model sends before its text: never read, never stored
        {
            "type": "content_block_start",
            "index": 0,
            "content_block": {"type": "thinking", "thinking": "", "signature": ""},
        },
        {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "c3R1Yg=="}},
        {"type": "content_block_stop", "index": 0},
    ]
    # The answers in three pieces, then the reviews: the answer must not wait for them. With
    # "stub:held" the reviews are kept back until the test has seen the answer leave the relay
    # (no clock decides the order); otherwise a pause stands between the two.
    gap = HOLD if note.startswith("stub:held") else 0.4
    return [
        _started(model),
        {"type": "ping"},
        *thinking,
        *_text(1, ANSWERS[:9], ANSWERS[9:31], ANSWERS[31:], gap, REVIEWS[:120], REVIEWS[120:]),
        *_stopped("end_turn"),
    ]


ERRORS = {  # note -> (HTTP status, error type, message)
    "stub:429": (429, "rate_limit_error", "stub: slow down"),
    "stub:400": (400, "invalid_request_error", "stub: no such option"),
    "stub:529": (529, "overloaded_error", "stub: overloaded"),
}


class Provider(BaseHTTPRequestHandler):
    """The stand-in for the Messages API.

    What it records is kept on the class: the server makes a new instance for every connection.
    """

    protocol_version = "HTTP/1.1"
    seen: list[dict] = []  # every request: {"who", "method", "path", "headers", "body"}
    answer_out = threading.Event()  # set by a test once the relay's `answer` event has reached it
    released: list[bool] = []  # one entry per HOLD: True when the answer released it, False when HOLD_S ran out

    def log_message(self, *_):
        """Print nothing: by default every request gets a line on stderr.

        Args:
            *_ (object): The line's format and values.
        """
        pass

    def _record(self, body=None) -> str:
        """Keep one request for the tests to read.

        Args:
            body (dict | None): Its JSON. None for a GET.

        Returns:
            str: The relay it came from, python or rust.
        """
        _, who, path = self.path.split("/", 2)  # each relay gets its own base URL: /python or /rust
        Provider.seen.append(
            {
                "who": who,
                "method": self.command,
                "path": "/" + path,
                "headers": {name.lower(): value for name, value in self.headers.items()},
                "body": body,
            }
        )
        return who

    def _json(self, status: int, payload: dict) -> None:
        """Send a reply that is not a stream.

        Args:
            status (int): The HTTP status.
            payload (dict): The JSON body.
        """
        data = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        """Answer GET /v1/models?limit=1: how both relays open the connection."""
        self._record()
        self._json(200, {"data": [], "has_more": False, "first_id": None, "last_id": None})

    def do_POST(self):
        """Answer POST /v1/messages: an error, a dropped connection, or the stream the ask's note picks.

        The note is the last text of the message: the relay puts it after the photos.
        """
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self._record(body)
        note = body["messages"][-1]["content"][-1]["text"]
        if note.startswith("stub:hangup"):  # the connection drops before any reply
            self.close_connection = True
            return
        if note[:8] in ERRORS:
            status, kind, message = ERRORS[note[:8]]
            return self._json(
                status, {"type": "error", "error": {"type": kind, "message": message}, "request_id": "req_stub"}
            )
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
    """List the requests one relay has made so far.

    Args:
        who (str): python or rust.
        method (str): The HTTP method.

    Returns:
        list[dict]: In order, as Provider recorded them.
    """
    return [request for request in Provider.seen if request["who"] == who and request["method"] == method]


@pytest.fixture(scope="module")
def relays():
    """Both relays, each pointed at the stand-in. Rust only when it is built.

    Yields:
        dict[str, Relay]: By kind, running for all the tests of this file.
    """
    ensure_schema()
    server = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    started = {}
    try:
        for kind in ["python"] + (["rust"] if RUST_RELAY.exists() else []):
            started[kind] = start_relay(
                kind,
                {
                    "LLM_PROVIDER": "anthropic",
                    "ANTHROPIC_API_KEY": KEY,
                    "LLM_WARM": "connection",
                    "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{server.server_port}/{kind}",  # never the real API
                },
            )
        yield started
    finally:
        for relay in started.values():
            stop_relay(relay)
        server.shutdown()


@pytest.fixture(params=["python", "rust"])
def relay(request, relays):
    """One relay after the other. The Rust runs are skipped when relay-rs is not built.

    Args:
        request (pytest.FixtureRequest): Says which one.
        relays (dict[str, Relay]): Those that run.

    Returns:
        Relay: The relay under test.
    """
    if request.param not in relays:
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    return relays[request.param]


def new_session(relay, headers, subject=None) -> str:
    """Open a session, and check that the relay would ask Claude, with the default model of each tier.

    Args:
        relay (Relay): The relay to open it on.
        headers (dict): The Authorization header.
        subject (str | None): The school subject, which the system prompt repeats.

    Returns:
        str: The session's id.
    """
    response = httpx.post(
        f"{relay.base}/v1/sessions", headers=headers, json={"device_label": "claude", "subject": subject}
    )
    assert response.status_code == 201, response.text
    assert response.json()["provider"] == "anthropic"
    assert response.json()["profiles"] == {
        "5": "claude-haiku-5-5@off",
        "10": "claude-opus-5-5@low",
        "30": "claude-opus-5-5@medium",
        "60": "claude-opus-5-5@high",
    }
    return response.json()["session_id"]


def call(ask_id: str) -> list[tuple]:
    """The llm_calls rows of an ask: every attempt leaves one.

    Args:
        ask_id (str): The ask.

    Returns:
        list[tuple]: Provider, model, effort, status, tokens in, tokens out, cost in USD, error.
    """
    return db(
        "select provider, model, effort, status, input_tokens, output_tokens, cost_usd::float8, error "
        "from llm_calls where ask_id = %s",
        (ask_id,),
    )


# --------------------------------------------------------------------------------- the reply


def ask_and_watch(relay, headers, session_id, *, note: str, on_event) -> list[tuple[str, dict]]:
    """Send an ask with a 10 s deadline and read it as it streams.

    Args:
        relay (Relay): The relay to ask.
        headers (dict): The Authorization header.
        session_id (str): The session the ask belongs to.
        note (str): The note, which picks the reply.
        on_event (Callable[[str], None]): Called with an event's name the moment it reaches this test.

    Returns:
        list[tuple[str, dict]]: The name and the data of each event, in order.
    """
    got, name = [], None
    with httpx.stream(
        "POST",
        f"{relay.base}/v1/sessions/{session_id}/asks",
        timeout=60,
        headers={**headers, "Idempotency-Key": str(uuid.uuid4())},
        data={"deadline_s": "10", "note": note},
        files=[("images", ("q.jpg", JPEG, "image/jpeg"))],
    ) as response:
        assert response.status_code == 200, response.read()
        for line in response.iter_lines():
            if line.startswith("event: "):
                name = line[7:]
            elif line.startswith("data: "):
                got.append((name, json.loads(line[6:])))
                on_event(name)
    return got


def test_answers_go_out_before_the_reviews_and_usage_is_stored(relay):
    """The answer leaves the relay while the reviews are still to come. Then: what the call cost, for two models.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
    headers = token("claude-alice")
    # No clock in this proof. The stand-in sends the answers, then keeps the reviews back until
    # this test holds the relay's `answer` event (or HOLD_S passes). A relay that waited for the
    # reviews before answering could only get them from the timeout: `released` would say False.
    Provider.answer_out.clear()
    Provider.released.clear()
    got = ask_and_watch(
        relay,
        headers,
        new_session(relay, headers),
        note="stub:held",
        on_event=lambda name: Provider.answer_out.set() if name == "answer" else None,
    )
    assert [name for name, _ in got] == ["accepted", "answer", "review", "done"]
    assert Provider.released == [True]  # the reviews left the provider only after the answer had left the relay
    accepted, answer, review, done = (data for _, data in got)
    assert (
        accepted["model"] == "claude-opus-5-5" and done["model"] == "claude-opus-5-5" and done["status"] == "answered"
    )
    assert answer["answers"] == [{"index": 1, "answer": "B", "confidence": 0.9}]
    assert (
        review["questions"][0]["answer_text"] == "Canberra"
        and review["questions"][0]["choices"][0]["key_error"] == "plus grande ville"
    )
    assert done["ttfa_ms"] <= done["total_ms"] and done["ttfa_ms"] < HOLD_S * 1000
    assert call(done["ask_id"]) == [
        ("anthropic", "claude-opus-5-5", "low", "ok", 1200, 300, pytest.approx(0.0108), None)
    ]

    haiku = events(ask(relay, headers, new_session(relay, headers), deadline=5))[-1][1]
    assert haiku["status"] == "answered" and haiku["model"] == "claude-haiku-5-5"
    assert call(haiku["ask_id"]) == [
        ("anthropic", "claude-haiku-5-5", "off", "ok", 1200, 300, pytest.approx(0.00027), None)
    ]


@pytest.mark.parametrize(
    "note, status, call_status, issue, names",
    [
        ("stub:refusal", "refused", "refused", "the model declined this request", ["accepted", "done"]),
        ("stub:max_tokens", "failed", "error", "reply truncated (max_tokens)", ["accepted", "answer", "done"]),
        (
            "stub:garbage",
            "failed",
            "error",
            "unparseable reply (no JSON object in the reply): I cannot read",
            ["accepted", "done"],
        ),
        ("stub:overloaded", "failed", "error", "", ["accepted", "answer", "done"]),
        ("stub:429", "failed", "error", "rate limited (429)", ["accepted", "done"]),
        ("stub:400", "failed", "error", "provider error 400", ["accepted", "done"]),
        ("stub:529", "failed", "error", "provider error 529", ["accepted", "done"]),
        ("stub:hangup", "failed", "error", "cannot reach the provider", ["accepted", "done"]),
    ],
)
def test_refusals_cut_replies_and_provider_errors(relay, note, status, call_status, issue, names):
    """Whatever goes wrong, the phone gets a status and one reason, and the call leaves its row.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
        note (str): The case the stand-in plays.
        status (str): How the ask ends.
        call_status (str): What its llm_calls row says.
        issue (str): How the reason begins.
        names (list[str]): The events the phone gets.
    """
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=10, note=note))
    done = got[-1][1]
    assert [name for name, _ in got] == names  # an answer already sent stays sent; no review follows a failure
    assert done["status"] == status and len(done["issues"]) == 1 and done["issues"][0].startswith(issue)
    if note in ERRORS and note != "stub:429":
        assert ERRORS[note][2] in done["issues"][0]  # the provider's own message is kept for the reader
    ((provider, _, _, stored_status, *_, error),) = call(done["ask_id"])  # one row, whatever happened
    assert (provider, stored_status, error) == ("anthropic", call_status, done["issues"][0])
    assert db("select status from asks where id = %s", (done["ask_id"],)) == [(status,)]


def test_a_refusal_is_settled_and_a_provider_error_is_not(relay):
    """The same key again: a refusal is replayed and not paid twice, after an error Claude is asked again.

    The second time with the note of the new request: the words typed on Try again, line break and all.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
    headers = token("claude-alice")
    session_id, refused, failed = new_session(relay, headers), uuid.uuid4(), uuid.uuid4()
    first = events(ask(relay, headers, session_id, key=refused, note="stub:refusal"))[-1][1]
    again = events(ask(relay, headers, session_id, key=refused))
    assert [name for name, _ in again] == ["accepted", "done"]
    assert again[-1][1]["status"] == "refused" and again[-1][1]["issues"] == first["issues"]
    assert [row[3] for row in call(first["ask_id"])] == ["refused"]

    first = events(ask(relay, headers, session_id, key=failed, note="stub:overloaded"))[-1][1]
    words = "Answer the question(s) in the photo.\nSeulement la question 2 : « l'été »"
    again = events(ask(relay, headers, session_id, key=failed, note=words))
    assert [name for name, _ in again] == ["accepted", "answer", "review", "done"]
    assert sent(relay.kind)[-1]["body"]["messages"][-1]["content"][-1] == {"type": "text", "text": words}
    assert db("select note from asks where id = %s", (first["ask_id"],)) == [(words,)]
    assert again[-1][1]["status"] == "answered" and again[-1][1]["ask_id"] == first["ask_id"]
    assert sorted(row[3] for row in call(first["ask_id"])) == ["error", "ok"]


def test_a_provider_that_goes_silent_is_cut_at_the_hard_cap(relay):
    """A stream that opens and then says nothing does not hold the ask past deadline plus grace.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=5, note="stub:silent"))  # the cap is 5 + 1 s
    assert [name for name, _ in got] == ["accepted", "timeout", "done"]
    done = got[-1][1]
    assert done["status"] == "failed" and done["ttfa_ms"] is None and 5900 < done["total_ms"] < 7500
    ((_, _, _, status, *_, error),) = call(done["ask_id"])
    assert status == "timeout" and error == "no reply within 6 s"


def test_the_model_that_served_is_the_one_stored(relay):
    """After a fallback the reply names another model: that name and its price are what is stored.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
    headers = token("claude-alice")
    got = events(ask(relay, headers, new_session(relay, headers), deadline=10, note="stub:fallback"))
    assert got[0][1]["model"] == "claude-opus-5-5" and got[-1][1]["model"] == "claude-opus-4-8"
    ((_, model, *_, cost, _),) = call(got[-1][1]["ask_id"])
    assert model == "claude-opus-4-8" and cost == pytest.approx(0.0135)  # at the price of the model that served
    assert db("select model from asks where id = %s", (got[-1][1]["ask_id"],)) == [("claude-opus-4-8",)]


# ------------------------------------------------------------------------------- the request

_shapes: dict[str, tuple[dict, dict]] = {}


def shapes(relay) -> tuple[dict, dict]:
    """What the provider received for a 5 s ask (one photo) and a 10 s ask (two photos, a note).

    Asked once per relay, then kept in _shapes.

    Args:
        relay (Relay): The relay to ask.

    Returns:
        tuple[dict, dict]: The two requests, as Provider recorded them.
    """
    if relay.kind not in _shapes:
        headers = token("claude-alice")
        session_id = new_session(relay, headers, subject="histoire")
        events(ask(relay, headers, session_id, deadline=5))
        events(ask(relay, headers, session_id, deadline=10, images=2, note="stub:ok, deux pages"))
        _shapes[relay.kind] = tuple(sent(relay.kind)[-2:])
    return _shapes[relay.kind]


def test_the_request_follows_the_claude_api_rules(relay):
    """The "Claude API rules" of CLAUDE.md, read off the requests themselves, for Haiku and for Opus.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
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
    photo = {
        "type": "image",
        "source": {"type": "base64", "media_type": "image/jpeg", "data": base64.b64encode(JPEG).decode()},
    }

    assert haiku["body"]["model"] == "claude-haiku-5-5" and haiku["body"]["output_config"]["effort"] == "low"
    assert haiku["body"]["thinking"] == {"type": "disabled"}  # only the @off profile turns thinking off
    assert "fallbacks" not in haiku["body"] and "anthropic-beta" not in haiku["headers"]  # Haiku 5.5 has no fallback
    assert haiku["body"]["messages"][0]["content"] == [
        photo,
        {"type": "text", "text": "Answer the question(s) in the photo."},
    ]

    assert opus["body"]["model"] == "claude-opus-5-5" and opus["body"]["output_config"]["effort"] == "low"
    assert "thinking" not in opus["body"]  # Opus 5.5 rejects disabled thinking: the effort is what is lowered
    assert (
        opus["body"]["fallbacks"] == "default"
        and opus["headers"]["anthropic-beta"] == "server-side-fallback-2026-07-01"
    )
    assert opus["body"]["messages"][0]["content"] == [
        {"type": "text", "text": "Page 1"},
        photo,
        {"type": "text", "text": "Page 2"},
        photo,
        {"type": "text", "text": "stub:ok, deux pages"},
    ]


def test_the_rust_relay_sends_what_the_official_sdk_sends(relays):
    """Rust has no official SDK: the request built by hand must equal the one the Python SDK makes.

    Args:
        relays (dict[str, Relay]): Both, or the test is skipped.
    """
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
    """Warming is a free GET with the key, so that the first ask finds the connection open.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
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
    """The ask's log line says who asked, which model answered and how it ended.

    The key, the token, the note, the subject, the answer and the photo are nowhere in the log.

    Args:
        relay (Relay): The relay under test, with the stand-in as its Claude API.
    """
    headers = token("claude-alice")
    note = "stub:ok une note très reconnaissable"
    done = events(
        ask(relay, headers, new_session(relay, headers, subject="géographie secrète"), deadline=10, note=note)
    )[-1][1]
    for _ in range(40):
        log = relay.log.read_text()
        if f"ask={done['ask_id']}" in log:
            break
        time.sleep(0.05)
    line = next(line for line in log.splitlines() if f"ask={done['ask_id']}" in line)
    assert "user=claude-alice" in line and "model=claude-opus-5-5" in line and "status=answered" in line
    for secret in (
        KEY,
        note,
        "reconnaissable",
        "secrète",
        "Canberra",
        "capitale",
        "Sydney",
        base64.b64encode(JPEG).decode()[:24],
        headers["Authorization"][7:],
    ):
        assert secret not in log, secret
