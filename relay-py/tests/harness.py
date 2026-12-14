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
    "GOOGLE_CLIENT_ID": "",
    "APPLE_BUNDLE_ID": "",
    "GOOGLE_JWKS_URL": "",
    "APPLE_JWKS_URL": "",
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
    """Create the test database if the server does not have it."""
    with psycopg.connect(ADMIN_DSN, autocommit=True) as conn:
        if not conn.execute("select 1 from pg_database where datname = 'askrelay_test'").fetchone():
            conn.execute("create database askrelay_test")


def fresh_database() -> None:
    """Empty the test database: the app that starts next applies every migration."""
    _create_database()
    with psycopg.connect(config.DATABASE_URL, autocommit=True) as conn:
        conn.execute("drop schema public cascade; create schema public;")


def ensure_schema() -> None:
    """Apply the migrations that are missing, as the Python relay does when it starts.

    The Rust relay expects them to be there.
    """
    _create_database()
    asyncio.run(store.db.migrate())


def db(sql: str, params: tuple = ()) -> list[tuple]:
    """Run one statement on the test database.

    Every statement must give rows: an update or an insert that returns nothing ends with `returning 1`.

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

    Returns:
        int: The port, on 127.0.0.1.
    """
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def start_relay(kind: str, extra: dict | None = None) -> Relay:
    """Start a relay as a process and wait until /healthz answers.

    What it prints goes to a file under .pytest_cache, which the tests of the logs read.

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
        """Open the gate on a port of its own, for as long as the tests run."""
        self.photos_left: float = math.inf  # how many uploads still get through
        self._deaf = False
        self._opened = threading.Event()  # what is held back waits for it, then is thrown away
        self._sockets: list[socket.socket] = []
        self._listener = socket.create_server(("127.0.0.1", 0), backlog=1)
        self.url = f"http://127.0.0.1:{self._listener.getsockname()[1]}"
        threading.Thread(target=self._accept, daemon=True).start()

    def open(self) -> None:
        """Let everything through again."""
        self.photos_left, self._deaf = math.inf, False
        self._opened.set()

    def close(self, after: int = 0) -> None:
        """Go silent: an upload is accepted and never answered. Everything but uploads still gets through.

        Args:
            after (int): How many uploads are let through first.
        """
        self._opened.clear()
        self.photos_left = after

    def stop_accepting(self) -> None:
        """Take no connection any more: those that are open end, and the queue of the listener is filled up."""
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
        """Connect every caller to the photo store, one thread for each direction."""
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

    Args:
        ask_id (str): The ask.

    Returns:
        list[str]: One status per llm_calls row: ok, refused, error or timeout.
    """
    return [status for (status,) in db("select status from llm_calls where ask_id = %s", (ask_id,))]
