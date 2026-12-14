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

    Returns:
        dict: `ok`, `name` and `kind`, which tells a Mac relay from an iPad one.
    """
    return {"ok": True, "name": config.RELAY_NAME, "kind": "mac"}


@router.post("/v1/warm", status_code=204)
async def warm(_: User = Depends(current_user)) -> Response:
    """Keep the model connection warm. The app calls this while its answer screen is open.

    Args:
        _ (User): The caller, only checked.

    Returns:
        Response: 204 at once: the warming goes on behind it.
    """
    spawn(llm.warm())
    return Response(status_code=204)
