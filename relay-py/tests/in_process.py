"""Helpers of the tests that call the app inside this process: test_api.py and accounts/.

`client` is the TestClient of conftest.py. `new_session` and `ask` are named after those of harness.py,
which do the same over HTTP to a relay started as a process.
"""

import uuid

from app import config, store
from harness import JPEG


def run(client, coro_fn, *args):
    """Run a coroutine in the app's own event loop, where its database pool lives.

    `auth` and `llm_calls` are built on this, and tests use it to read a row, to look into the photo store or to change
    a user behind the app's back. The `client` fixture has started that loop, on a thread of its own. The test's thread
    waits here until the coroutine is done, while the loop goes on with the app's background tasks.

    Args:
        client (TestClient): The app.
        coro_fn (Callable[..., Awaitable]): The async function to call, of the app or of the test.
        *args (object): Its arguments.

    Returns:
        object: Its result. What it raises is raised here.
    """
    return client.portal.call(coro_fn, *args)


def auth(client, name: str) -> dict:
    """Create a user, or enable them again, and sign their token.

    Every test of `test_api.py` that acts as a user begins with this and gives the header to `new_session`, to `ask` or
    to a request of its own. The user is written by `upsert_user`, on the app's loop through `run`, and the token is
    signed by `make_token`: the same two steps as in `app.pair`. On each request `current_user` then checks it like the
    token of any phone. A name that another test has used gives the same user again, with everything that user has
    asked.

    Args:
        client (TestClient): The app.
        name (str): The user's name.

    Returns:
        dict: The Authorization header to send.
    """
    user = run(client, store.accounts.upsert_user, name)
    return {"Authorization": "Bearer " + config.make_token(user["id"], user["token_version"])}


def new_session(client, headers) -> str:
    """Open a session.

    A test calls this after `auth`, and every `ask` needs the id it returns. The request goes through the whole app, the
    token check included, up to `create_session` in `app/routes/sessions.py`; only the network is missing. In the
    account tests `life` uses it too, when it lets a user ask and practise.

    Args:
        client (TestClient): The app.
        headers (dict): The Authorization header.

    Returns:
        str: The session's id.
    """
    resp = client.post("/v1/sessions", headers=headers, json={"device_label": "pytest"})
    assert resp.status_code == 201, resp.text
    return resp.json()["session_id"]


def ask(
    client,
    headers,
    session_id,
    *,
    key=None,
    deadline=10,
    images=1,
    payload=JPEG,
    note=None,
    name="q.jpg",
    mime="image/jpeg",
):
    """Send one ask, as the app does, and read the whole reply.

    It follows `new_session` and drives `create_ask`, which starts `run_ask` or `replay` as a task in the app. All of it
    happens in this process, so a test can replace a part of the app with `monkeypatch` before it asks. The call comes
    back when the whole reply has been read, `done` included. For two asks at once a test calls it from two threads: in
    the app both are tasks on the same event loop.

    Args:
        client (TestClient): The app.
        headers (dict): The Authorization header.
        session_id (str): The session the ask belongs to.
        key (uuid.UUID | None): The Idempotency-Key. None: a new one.
        deadline (float): The time limit, in seconds.
        images (int): How many photos to send, all alike.
        payload (bytes): The content of each photo.
        note (str | None): The note. "fake:fail" makes the fake model fail.
        name (str): The file name of each photo.
        mime (str): The content type each photo claims.

    Returns:
        httpx.Response: The reply, whatever its status.
    """
    files = [("images", (name, payload, mime)) for _ in range(images)]
    return client.post(
        f"/v1/sessions/{session_id}/asks",
        headers={**headers, "Idempotency-Key": str(key or uuid.uuid4()), "X-Client-Prep-Ms": "41"},
        data={"deadline_s": str(deadline)} | ({"note": note} if note else {}),
        files=files,
    )
