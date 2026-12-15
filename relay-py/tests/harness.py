"""What every test stands on: the environment, the test database, and relays started as processes.

Import it before the app, which reads its environment once, when it is imported: conftest.py does.
Nothing here is a test. The tests that start a relay (test_contract.py, test_relay_rs.py,
test_claude.py, test_web.py) talk to it over HTTP, then read Postgres, the photo store and its log.
The tests that call the app inside this process have their own helpers in in_process.py.
Needs `docker compose up -d`.
"""

import asyncio
import json
import math
import os
import socket
import subprocess
import sys
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

RELAY_ENV = {
    "RELAY_SECRET": "test-secret-" + "x" * 32,
    "DATABASE_URL": "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay_test",
    "S3_BUCKET": "askrelay-test",
    "LLM_PROVIDER": "fake",
    "EMBED_MODEL": "fake",
    "LLM_WARM": "off",
    "PRACTICE_SCOPE": "own",
    # empty = "not set": keeps a developer's .env from leaking into the tests
    "LLM_MODEL": "",
    "LLM_BASE_URL": "",
    "LLM_STRUCTURED": "",
    "REPLY_LANGUAGE": "",
    "PROFILE_5": "",
    "PROFILE_10": "",
    "PROFILE_30": "",
    "PROFILE_60": "",
    "FAKE_TTFA_S": "",
    "FAKE_REVIEW_S": "",
    "SIGN_UP": "invite",  # what most tests are about. test_open_sign_up.py opens the door.
    "GOOGLE_CLIENT_ID": "",
    "APPLE_BUNDLE_ID": "",
    "GOOGLE_JWKS_URL": "",
    "APPLE_JWKS_URL": "",
    "SUPABASE_AUTH_URL": "",
    "SUPABASE_KEY": "",
}
os.environ.update(RELAY_ENV)  # for the app in this process, and for what a test starts: it inherits this environment

import httpx  # noqa: E402
import psycopg  # noqa: E402

from app import config, store  # noqa: E402

# The tests empty the database the app is on: never let that be the one of a developer's .env.
assert config.DATABASE_URL == RELAY_ENV["DATABASE_URL"], "the app was imported before harness.py set the environment"

ROOT = Path(__file__).resolve().parents[2]
RELAY_DIR = ROOT / "relay-py"
RUST_RELAY = ROOT / "relay-rs" / "target" / "release" / "relay-rs"
ADMIN_DSN = "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay"
JPEG = b"\xff\xd8\xff\xe0" + b"askrelay-test-image" * 8
# What only the relays under test get: a short grace so the hard cap is testable, a low size limit.
# Empty = "not set": a developer's .env decides neither the routing nor the provider of a test.
ONLY_FOR_THE_RELAY = {
    "REVIEW_GRACE_SECONDS": "1",
    "MAX_IMAGE_BYTES": "600000",
    "HOST": "127.0.0.1",
    "ASKS_VIA": "",
    "PYTHON_RELAY_URL": "",
    "EMBED_EVERY_S": "",
    "ANTHROPIC_API_KEY": "",
    "ANTHROPIC_AUTH_TOKEN": "",
    "ANTHROPIC_BASE_URL": "",
}


# ---------------------------------------------------------------------------- the test database


def _create_database() -> None:
    """Create the test database if the server does not have it.

    `fresh_database` and `ensure_schema` both start with this, so a server that `docker compose up -d` has just started
    is enough to run the tests. It goes in through the everyday database `askrelay`, because nobody can connect to one
    that does not exist yet. The tests touch that database nowhere else: everything after this happens in
    `askrelay_test`.
    """
    with psycopg.connect(ADMIN_DSN, autocommit=True) as conn:
        if not conn.execute("select 1 from pg_database where datname = 'askrelay_test'").fetchone():
            conn.execute("create database askrelay_test")


def fresh_database() -> None:
    """Empty the test database: the app that starts next applies every migration.

    The `client` fixture of `conftest.py` calls this once, just before it opens the app. The table `schema_migrations`
    goes with all the others, so `migrate`, which the app runs at its start, finds nothing applied and builds everything
    anew. The tests that start a relay as a process never empty the database: where the tables must be there first they
    call `ensure_schema`, which keeps what is in them.
    """
    _create_database()
    with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
        conn.execute("drop schema public cascade; create schema public;")


def ensure_schema() -> None:
    """Apply the migrations that are missing, as the Python relay does when it starts.

    The Rust relay expects them to be there.

    The fixtures of `test_contract.py` and `test_claude.py` call this before they start a relay, and so does everything
    in `test_relay_rs.py` that starts one. It runs the app's own `migrate`, in an event loop made for this one call.
    Without it a Rust relay that starts first would miss a migration in `open_database` and stop at once. When the tests
    inside this process have run before, nothing is left to apply.
    """
    _create_database()
    asyncio.run(store.db.migrate())


def db(sql: str, params: tuple = ()) -> list[tuple]:
    """Run one statement on the test database.

    Every statement must give rows: an update or an insert that returns nothing ends with `returning 1`.

    The tests of the relays as processes use this to read what a relay has stored, and sometimes to change a row behind
    its back. `token`, `model_calls` and `stored_photos` are built on it. Each call opens a connection of its own, apart
    from the pool of any relay, so it sees what has been committed even while an ask is still running. A change is
    committed at once and is there for the relay's next query.

    Args:
        sql (str): The statement, with %s where a parameter goes.
        params (tuple): The parameters, in order.

    Returns:
        list[tuple]: All the rows.
    """
    with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
        return conn.execute(sql, params).fetchall()


# ------------------------------------------------------------------------- relays as processes


@dataclass
class Relay:
    """One relay running as a process of its own."""

    kind: str  # python | rust
    base: str
    process: subprocess.Popen
    log: Path
    behind: "Relay | None" = None  # the Python relay a Rust relay passes requests to


def free_port() -> int:
    """Find a port nobody uses. It is only free, not kept: use it at once.

    `start_relay` calls this for every relay, and so do the places in `test_relay_rs.py` that run the Rust program
    themselves. The number goes to the relay as `PORT`. With a new one each time several relays can run side by side,
    and those that a developer has open on 8000 and 8001 are left alone.

    Returns:
        int: The port, on 127.0.0.1.
    """
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def start_relay(kind: str, extra: dict | None = None) -> Relay:
    """Start a relay as a process and wait until /healthz answers.

    What it prints goes to a file under .pytest_cache, which the tests of the logs read.

    The fixtures of the relay tests call this, and so do the tests that stop one relay and start the next. The Python
    relay is `app.main:app` under uvicorn, its web server, run by the same interpreter as the tests; the Rust one is the
    program that `cargo build --release` has left in `relay-rs/target`. Neither of them listens before its own start is
    complete. So when this comes back, the Python relay has applied the migrations, and the Rust relay holds the writer
    lock, which allows one writer per database, and has read every stored key. From then on the relay runs beside the
    test, which talks to it over HTTP, until `stop_relay` ends it.

    Args:
        kind (str): python or rust.
        extra (dict | None): Environment variables on top of those of every test.

    Returns:
        Relay: Running, on a port of its own.

    Raises:
        RuntimeError: It ended, or /healthz gave no 200 in 150 tries (0.1 s apart while nobody listens there).
            It is stopped by then, and the message carries the end of its log.
    """
    port = free_port()
    log = RELAY_DIR / ".pytest_cache" / f"contract-{kind}-{port}.log"
    log.parent.mkdir(exist_ok=True)
    env = {**os.environ, **RELAY_ENV, **ONLY_FOR_THE_RELAY, **(extra or {}), "PORT": str(port)}
    if kind == "python":
        command, cwd = [sys.executable, "-m", "uvicorn", "app.main:app", "--port", str(port)], RELAY_DIR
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
    """Stop a relay, and the one behind it. Killed if it is still there 5 seconds after being asked.

    Every fixture or test that has started a relay ends with this, also when one of its checks has failed. The relay in
    front goes first, then it calls itself for the one behind. Once a Rust relay is gone, Postgres releases its writer
    lock, so the next one can start on the same database: the tests of a restart depend on that. `start_relay` and
    `start_pair` call it too, when a start has gone wrong.

    Args:
        relay (Relay): The one to stop. It may be dead already.
    """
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
    """Start the two relays as they run in service: Rust in front, the Python relay behind it.

    Python first: it applies the migrations, and the Rust relay must be given its address. When the Rust
    relay does not start, the Python one is stopped too.

    The tests that need both relays call this, `test_contract.py` and `test_web.py` among them. It calls `start_relay`
    twice, first for the Python relay and then for the Rust one, and each call comes back only when `/healthz` answers.
    The two run as processes of their own beside the test, until `stop_relay` ends them.

    Args:
        rust_extra (dict | None): Environment variables for the Rust relay only.
        python_extra (dict | None): Environment variables for the Python relay only.

    Returns:
        Relay: The one in front, with the other as its `behind`.

    Raises:
        RuntimeError: One of the two did not start (start_relay).
    """
    behind = start_relay("python", python_extra)
    try:
        front = start_relay("rust", {**(rust_extra or {}), "PYTHON_RELAY_URL": behind.base})
    except BaseException:
        stop_relay(behind)
        raise
    front.behind = behind
    return front


# ------------------------------------------------------------------ a photo store that can fall silent


class Gate:
    """The way to the photo store, which a test can close. The relay under test has it as its S3_ENDPOINT.

    It passes bytes on as they are: the relay signs its requests for this address, and the store checks them.
    """

    def __init__(self) -> None:
        """Open the gate on a port of its own, for as long as the tests run.

        The `gate` fixture of `test_contract.py` makes one for the whole file, before the first relay starts, and each
        relay gets its `url` as `S3_ENDPOINT`. The port is open from here on; `_accept` takes the callers on a thread
        beside the tests, which ends with them. The queue of the listener is kept short because `stop_accepting` has to
        fill it later.
        """
        self.photos_left: float = math.inf  # how many uploads still get through
        self._deaf = False
        self._opened = threading.Event()  # what is held back waits for it, then is thrown away
        self._sockets: list[socket.socket] = []
        self._listener = socket.create_server(("127.0.0.1", 0), backlog=1)
        self.url = f"http://127.0.0.1:{self._listener.getsockname()[1]}"
        threading.Thread(target=self._accept, daemon=True).start()

    def open(self) -> None:
        """Let everything through again.

        The `photo_store` fixture calls this after each test that takes it, so the next one finds a store that answers.
        Tests also call it themselves halfway, to show that the photos are stored once the store is back. The two values
        change before `_opened` is set, so that whatever goes on from there finds the gate open: `_accept`, which this
        wakes up, and every new upload. An upload that was held back is not sent on: its connection ends, and the relay
        has given it up by then.
        """
        self.photos_left, self._deaf = math.inf, False
        self._opened.set()

    def close(self, after: int = 0) -> None:
        """Go silent: an upload is accepted and never answered. Everything but uploads still gets through.

        The tests of a silent photo store call this, through the `photo_store` fixture, before they send their ask. No
        connection is cut: `_pass_on`, on the thread of each connection, looks at the count when the next upload comes.
        The event is cleared before the count changes, so an upload that finds no place left really waits instead of
        being thrown away at once. The relay then reaches its own time limit for the photos and sends `done` without
        them.

        Args:
            after (int): How many uploads are let through first.
        """
        self._opened.clear()
        self.photos_left = after

    def stop_accepting(self) -> None:
        """Take no connection any more: those that are open end, and the queue of the listener is filled up.

        `test_a_photo_store_that_hangs_costs_three_seconds_and_no_answer` calls this in the run named `not accepting`;
        the one named `silent` uses `close`. With `close` the relay has a connection and gets no reply, here it does not
        even get the connection. Those that are open must be cut first, with `_hang_up`, since both relays keep theirs
        for the next upload. `_accept` may take one last caller meanwhile and then waits with it, on its own thread,
        until `open`.
        """
        self._opened.clear()
        self._deaf = True
        for sock in self._sockets:
            _hang_up(sock)
        waiting, refused = [], 0
        while refused < 2:  # the first one can still be taken by _accept(), which makes room for one more
            sock = socket.socket()
            sock.settimeout(0.3)
            waiting.append(sock)
            try:
                sock.connect(self._listener.getsockname())
            except TimeoutError:
                refused += 1
        self._sockets = waiting  # kept: a socket that is collected is closed, and leaves the queue

    def _accept(self) -> None:
        """Connect every caller to the photo store, one thread for each direction.

        `Gate.__init__` starts this on a thread, where it goes round until the tests end. For each connection of a relay
        it opens one to the real photo store, whose address `config.S3_ENDPOINT` still has in this process, and leaves
        the rest to two threads of `_pass_on`. So a connection that is held back does not keep the others waiting. After
        `stop_accepting` it is the other way round: the one caller it still takes holds it up until `open`, and those
        behind it stay in the queue.
        """
        while True:
            near, _ = self._listener.accept()
            if self._deaf:
                self._opened.wait()
            store_at = urlsplit(config.S3_ENDPOINT)
            far = socket.create_connection((store_at.hostname, store_at.port))
            self._sockets += [near, far]
            for pair in ((near, far), (far, near)):
                threading.Thread(target=self._pass_on, args=pair, daemon=True).start()

    def _pass_on(self, source: socket.socket, sink: socket.socket) -> None:
        """Copy one direction of a connection until either end hangs up, or until an upload meets a closed gate.

        `_accept` starts two threads of this for each connection, one for what the relay sends and one for what the
        store answers. Each piece is looked at before it goes on, so an upload that is held back never reaches the
        store. Whichever thread sees the end first hangs up both sockets, and that wakes the other one out of its
        `recv`. The relay sends the photos of an ask one after the other, so the count needs no lock.

        Args:
            source (socket.socket): Read from.
            sink (socket.socket): Written to.
        """
        try:
            while data := source.recv(65536):
                if data.startswith(b"PUT "):
                    if self.photos_left <= 0:
                        self._opened.wait()
                        break
                    self.photos_left -= 1
                sink.sendall(data)
        except OSError:
            pass  # the other direction hung up first
        _hang_up(source)
        _hang_up(sink)


def _hang_up(sock: socket.socket) -> None:
    """End a connection, also for a thread that waits on it.

    `Gate.stop_accepting` calls this for every connection that is open, and `Gate._pass_on` for its two sockets when it
    ends. A thread that sits in `recv` on the same connection then wakes up, does the same and ends too. So one socket
    can be hung up twice, which is why an error is no reason to stop here.

    Args:
        sock (socket.socket): It may have ended already.
    """
    try:
        sock.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass


# ------------------------------------------------------------- a user, a session, an ask, over HTTP


def token(name: str) -> dict:
    """Create a user, or enable them again, and sign their token.

    Nearly every test against a relay as a process begins with this, then goes on to `new_session` and `ask` with the
    header it returns. No relay takes part: the user is written into Postgres with `db`, and the token is signed in this
    process. Both relays accept it all the same, because `start_relay` has given them the same `RELAY_SECRET`. It does
    for a test what `app.pair` does for a person.

    Args:
        name (str): The user's name.

    Returns:
        dict: The Authorization header to send.
    """
    ((user_id, version),) = db(
        "insert into users (name) values (%s) on conflict (name) do update set revoked_at = null "
        "returning id, token_version",
        (name,),
    )
    return {"Authorization": "Bearer " + config.make_token(user_id, version)}


def new_session(relay: Relay, headers: dict) -> str:
    """Open a session.

    It stands between `token` and `ask` in most tests of a relay, as it does in the app. `create_session` answers, in
    whichever relay the test has started; a Rust relay that is only a proxy passes the request on to Python. A Rust
    relay that answers itself also keeps the session in memory, so the first ask in it waits for no query.
    `test_claude.py` has a `new_session` of its own, which checks the models as well.

    Args:
        relay (Relay): The relay to open it on.
        headers (dict): The Authorization header.

    Returns:
        str: The session's id.
    """
    response = httpx.post(f"{relay.base}/v1/sessions", headers=headers, json={"device_label": "contract"})
    assert response.status_code == 201, response.text
    return response.json()["session_id"]


def ask(
    relay: Relay,
    headers: dict,
    session_id: str,
    *,
    key=None,
    deadline=10,
    images=1,
    payload=JPEG,
    note=None,
    send_key=True,
) -> httpx.Response:
    """Send one ask, as the app does, and read the whole reply.

    Tests call this after `new_session` and mostly hand the reply to `events`. The request goes to `create_ask`, in
    whichever relay is running. The call comes back only when the relay has closed the stream, after `done`. A test that
    needs two asks at once, or wants to do something meanwhile, therefore sends it from a thread of its own. One that
    needs the moment of each event reads the stream itself, as `watch` and `ask_and_watch` do.

    Args:
        relay (Relay): The relay to ask.
        headers (dict): The Authorization header.
        session_id (str): The session the ask belongs to.
        key (uuid.UUID | None): The Idempotency-Key. None: a new one.
        deadline (int | str | None): The time limit, in seconds, sent as it is written. None leaves it out.
        images (int): How many photos to send, all alike.
        payload (bytes): The content of each photo.
        note (str | None): The note. "fake:ttfa=2" slows the fake model, "fake:fail" makes it fail, "stub:…" picks a
            reply in test_claude.py.
        send_key (bool): False leaves the Idempotency-Key out.

    Returns:
        httpx.Response: The reply, whatever its status.
    """
    extra = {"Idempotency-Key": str(key or uuid.uuid4())} if send_key else {}
    data = ({} if deadline is None else {"deadline_s": str(deadline)}) | ({"note": note} if note else {})
    return httpx.post(
        f"{relay.base}/v1/sessions/{session_id}/asks",
        headers={**headers, **extra, "X-Client-Prep-Ms": "41"},
        data=data,
        files=[("images", ("q.jpg", payload, "image/jpeg")) for _ in range(images)],
        timeout=60,
    )


def events(response: httpx.Response) -> list[tuple[str, dict]]:
    """Check that a reply is an event stream, and read it.

    Most tests put the reply of `ask` straight into this, be it the `ask` of this file or that of `in_process.py`. What
    comes out is what the relay has put into its `Flight`, the list of events of a running ask: the names tell the
    order, and the last entry, `done`, tells the result. When the relay has refused the request, the test stops here and
    shows the relay's own sentence. All events have arrived by now, so this shows their order and not their moments.

    Args:
        response (httpx.Response): The reply to an ask.

    Returns:
        list[tuple[str, dict]]: The name and the data of each event, in order.
    """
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
    """Read how the model calls of an ask ended.

    The tests of `test_contract.py` and `test_relay_rs.py` use this to see how often the model was asked for one
    question. `finish_ask` in the relay writes one row for each call, together with the result and before `done` goes
    out, so the rows are there once the stream has been read. A replay, which sends the stored result again, adds none.
    The rows come in no fixed order: a test that expects different ones sorts them.

    Args:
        ask_id (str): The ask.

    Returns:
        list[str]: One status per llm_calls row: ok, refused, error or timeout.
    """
    return [status for (status,) in db("select status from llm_calls where ask_id = %s", (ask_id,))]
