"""Sessions: opened by the app at launch, listed as history, ended."""

from __future__ import annotations

from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, Field

from .. import config, llm, store
from ..background import spawn
from ..users import User, current_user

router = APIRouter()


class SessionIn(BaseModel):
    """What the app says when it opens a session."""

    device_label: str = Field(min_length=1, max_length=100)
    subject: str | None = Field(default=None, max_length=200)
    locale: str | None = Field(default=None, max_length=20)
    meta: dict = Field(default_factory=dict)


@router.post("/v1/sessions", status_code=201)
async def create_session(body: SessionIn, user: User = Depends(current_user)) -> dict:
    """Open a session, and warm the model connection for the ask that follows.

    Args:
        body (SessionIn): The device, and the subject the model will be told.
        user (User): The caller.

    Returns:
        dict: The session's id, and what the relay offers: provider, deadlines, the model of each one.
    """
    row = await store.sessions.create_session(user.id, body.device_label, body.subject, body.locale, body.meta)
    spawn(llm.warm())
    return {
        "session_id": row["id"],
        "provider": config.PROVIDER,
        "deadlines": [int(d) for d in config.DEADLINES],
        "default_deadline_s": config.DEFAULT_DEADLINE,
        "profiles": {str(d): str(p) for d, p in config.PROFILES.items()},
    }


@router.get("/v1/sessions")
async def list_sessions(user: User = Depends(current_user)) -> list[dict]:
    """List the user's history: the sessions with at least one ask, newest first.

    Args:
        user (User): The caller.

    Returns:
        list[dict]: At most 50 sessions with their counts, median times and cost.
    """
    return await store.sessions.list_sessions(user.id)


@router.get("/v1/sessions/{session_id}")
async def get_session(session_id: UUID, user: User = Depends(current_user)) -> dict:
    """Show a session with its asks. It is also how an app that lost a stream finds its answer.

    Args:
        session_id (UUID): The session.
        user (User): The caller.

    Returns:
        dict: `session`, and `asks` with their questions, oldest first.

    Raises:
        HTTPException: 404 for a session that is unknown or another user's.
    """
    session = await store.sessions.get_session(session_id, user.id)
    if session is None:
        raise HTTPException(status_code=404, detail="unknown session")
    return {"session": session, "asks": await store.asks.ask_results(session_id=session_id)}


@router.post("/v1/sessions/{session_id}/end")
async def end_session(session_id: UUID, user: User = Depends(current_user)) -> dict:
    """End a session: it takes no more asks. Ending it twice keeps the first moment.

    Args:
        session_id (UUID): The session.
        user (User): The caller.

    Returns:
        dict: Its counts, median times and cost.

    Raises:
        HTTPException: 404 for a session that is unknown or another user's.
    """
    summary = await store.sessions.end_session(session_id, user.id)
    if summary is None:
        raise HTTPException(status_code=404, detail="unknown session")
    return summary
