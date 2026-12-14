"""Helpers of the tests that call the app inside this process: test_api.py and accounts/.

`client` is the TestClient of conftest.py. `new_session` and `ask` are named after those of harness.py,
which do the same over HTTP to a relay started as a process.
"""

import uuid

from app import config, store
from harness import JPEG


def run(client, coro_fn, *args):
    """Run a coroutine in the app's own event loop, where its database pool lives.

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
