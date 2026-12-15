"""Is the relay there, and is its model connection warm?"""

from __future__ import annotations

from fastapi import APIRouter, Depends
from fastapi.responses import Response

from .. import config, llm
from ..background import spawn
from ..users import User, current_user

router = APIRouter()


@router.get("/healthz")
async def healthz() -> dict:
    """Say that the relay is up, and its name. No token needed.

    The app asks this when an address is typed or a link is opened (`greet`), and each time its answer screen appears
    (`refreshStatus`), to show the name of the relay and how long a round trip takes. In front of this relay the Rust
    one usually answers with its own copy. The tests and `ios/Tools/live-test.sh` ask every relay they start until it
    answers. Here that is possible only when `lifespan` has opened the database, so an answer means that the relay is
    ready.

    Returns:
        dict: `ok`, `name` and `kind`, which tells a Mac relay from an iPad one.
    """
    return {"ok": True, "name": config.RELAY_NAME, "kind": "mac"}


@router.post("/v1/warm", status_code=204)
async def warm(_: User = Depends(current_user)) -> Response:
    """Keep the model connection warm. The app calls this while its answer screen is open.

    In the app a task that `AppModel.prepare` has started sends this every 25 seconds, which also keeps the connection
    from the phone to the relay open. `spawn` runs the `warm` of `app/llm/__init__.py`, which tries something every 20
    seconds at most, however many phones ask. As long as the Rust relay answers the asks, its own `warm` gets these
    requests, and none of them comes here.

    Args:
        _ (User): The caller, only checked.

    Returns:
        Response: 204 at once: the warming goes on behind it.
    """
    spawn(llm.warm())
    return Response(status_code=204)
