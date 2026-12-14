"""Stored questions: search, history, the photo a question was read from."""

from __future__ import annotations

from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query
from fastapi.responses import Response

from .. import embeddings, photos, store
from ..users import User, current_user

router = APIRouter()


@router.get("/v1/search")
async def search(
    q: str = Query(min_length=1, max_length=500), k: int = Query(5, ge=1, le=50), user: User = Depends(current_user)
) -> list[dict]:
    """Find stored questions by meaning: the words, and even the language, may differ.

    A question without an embedding is not found yet: main.embed_missing() gives it one.

    Args:
        q (str): What to look for, in the user's words.
        k (int): How many results at most.
        user (User): The caller.

    Returns:
        list[dict]: The user's closest questions, best first, each with its `similarity`.
    """
    vector = (await embeddings.embed([q]))[0]
    return await store.questions.search(user.id, vector, k)


@router.get("/v1/questions")
async def questions(user: User = Depends(current_user)) -> list[dict]:
    """List the user's latest questions with their answers, newest first.

    Args:
        user (User): The caller.

    Returns:
        list[dict]: At most 100 questions.
    """
    return await store.questions.recent_questions(user.id)


@router.get("/v1/questions/{question_id}/image")
async def question_image(question_id: UUID, user: User = Depends(current_user)) -> Response:
    """Send the photo a question was read from: the first page of its ask.

    Who may see it is decided by PRACTICE_SCOPE, as in practice: with `all`, every user of this relay.

    Args:
        question_id (UUID): The question.
        user (User): The caller.

    Returns:
        Response: The JPEG.

    Raises:
        HTTPException: 404 when the question is unknown to this user, or was stored without a photo.
    """
    question = await store.questions.get_question(question_id, user.id)
    if question is None or not question["images"]:
        raise HTTPException(status_code=404, detail="no photo for this question")
    return Response(await photos.get_image(question["images"][0]["key"]), media_type="image/jpeg")
