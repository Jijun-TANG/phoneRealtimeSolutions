"""The ask route: what came is checked, then the ask starts, is joined, or is replayed."""

from __future__ import annotations

import time
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, File, Form, Header, HTTPException, Request, UploadFile
from fastapi.responses import StreamingResponse

from .. import config, store
from ..asks import flights
from ..asks.run import replay, run_ask
from ..background import spawn
from ..users import User, current_user

router = APIRouter()


async def _read_photos(images: list[UploadFile]) -> list[bytes]:
    """Read the uploaded photos into memory, or refuse them.

    Args:
        images (list[UploadFile]): The `images` parts of the form.

    Returns:
        list[bytes]: The JPEGs, in the order they were sent.

    Raises:
        HTTPException: 422 for how many there are, 413 for one over MAX_IMAGE_BYTES, 415 for one that is not a JPEG.
    """
    if not 1 <= len(images) <= config.MAX_IMAGES:
        raise HTTPException(status_code=422, detail=f"send 1 to {config.MAX_IMAGES} images")
    blobs = [await upload.read() for upload in images]
    for blob in blobs:
        if len(blob) > config.MAX_IMAGE_BYTES:
            raise HTTPException(status_code=413, detail="image too large")
        if not blob.startswith(b"\xff\xd8\xff"):
            raise HTTPException(status_code=415, detail="images must be JPEG")
    return blobs


@router.post("/v1/sessions/{session_id}/asks")
async def create_ask(
    request: Request,
    session_id: UUID,
    images: list[UploadFile] = File(...),
    deadline_s: float | None = Form(None),
    note: str | None = Form(None),
    idempotency_key: UUID = Header(...),
    x_client_prep_ms: int | None = Header(None),
    user: User = Depends(current_user),
) -> StreamingResponse:
    """Answer the question in the photos, as a stream of events that ends with `done`.

    Idempotent: a key that was used before joins its running ask, or gets the stored one again, even after the
    session has ended. Never a second model call, but for an ask that is not settled and that nobody runs: it
    failed, or it is still `pending` (the relay stopped, or could not store the result). That one is run again, under
    the same id.

    Args:
        request (Request): Carries the moment its headers arrived (main.Arrival).
        session_id (UUID): An open session of the caller.
        images (list[UploadFile]): The photos, one per page, 1 to MAX_IMAGES JPEGs.
        deadline_s (float | None): One of config.DEADLINES. None: the relay's default.
        note (str | None): What the user adds for the model.
        idempotency_key (UUID): One per ask: a retry sends the same one.
        x_client_prep_ms (int | None): What the phone spent between the tap and this request.
        user (User): The caller.

    Returns:
        StreamingResponse: The events of BUILD_PLAN §6.3.

    Raises:
        HTTPException: 404 for an unknown session, 409 for one that has ended and for a key under which another
            user's ask runs or is stored, 422 for a deadline that is not offered. _read_photos() refuses photos with
            413, 415 and 422.
    """
    t0 = time.perf_counter()
    deadline = config.DEFAULT_DEADLINE if deadline_s is None else deadline_s
    # FastAPI gives None for an empty field too. The form is read already: nothing is waited for.
    empty = deadline_s is None and "deadline_s" in await request.form()
    if empty or deadline not in config.DEADLINES:
        raise HTTPException(status_code=422, detail=f"deadline_s must be one of {[int(d) for d in config.DEADLINES]}")
    blobs = await _read_photos(images)

    key = idempotency_key
    not_yours = HTTPException(status_code=409, detail="this Idempotency-Key belongs to another ask")
    flight = await flights.running(key)
    if flight is not None and flight.user_id != user.id:
        raise not_yours
    if flight is None:  # no await between the lookup and the insert: one flight per key
        flight = flights.INFLIGHT[key] = flights.Flight(user.id)
        try:
            session, existing = await store.asks.precheck(session_id, user.id, key)
            if existing is not None and existing["user_id"] != str(user.id):
                raise not_yours
            settled = existing is not None and existing["settled"]
            if not settled and session is None:
                raise HTTPException(status_code=404, detail="unknown session")
            if not settled and session["ended_at"] is not None:
                raise HTTPException(status_code=409, detail="this session has ended")
        except BaseException:
            flight.refused = True
            flights.leave(key, flight)
            raise
        finally:
            flight.decided.set()  # those who waited for this join the flight, or look at the key again
        ask_id = uuid4() if existing is None else UUID(existing["id"])
        if settled:
            spawn(replay(flight, key=key, ask_id=ask_id, images=blobs))
        else:
            spawn(
                run_ask(
                    flight,
                    key=key,
                    ask_id=ask_id,
                    user=user,
                    session_id=session_id,
                    subject=session["subject"],
                    images=blobs,
                    deadline_s=deadline,
                    note=note,
                    prep_ms=x_client_prep_ms,
                    t0=t0,
                    t_in=request.scope.get("askrelay.t_in"),
                )
            )
    return StreamingResponse(
        flight.stream(),
        media_type="text/event-stream",
        headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"},
    )
