"""The photo store: any S3-compatible server, reached only through S3_ENDPOINT."""

from __future__ import annotations

import asyncio
import hashlib
import logging
from collections.abc import Sequence
from concurrent.futures import ThreadPoolExecutor
from functools import cache
from uuid import UUID

import boto3
from botocore.client import BaseClient
from botocore.config import Config as BotoConfig
from botocore.exceptions import ClientError

from . import config

log = logging.getLogger("relay.store")  # the logger of everything that stores

STORE_LIMIT_S = 3.0  # what the store gets for all the photos of an ask together. STORE_LIMIT in relay-rs/src/s3.rs

# boto3 blocks a thread, and nothing can stop it: an upload given up at the limit keeps its thread until boto3 gives up
# too. So the uploads have threads of their own, and a store that hangs takes none from the embeddings and the rest.
# ponytail: 16 uploads at once. An ask that finds them all busy waits within its own limit. A store that drips its reply
# keeps a thread for as long as it drips: boto3 limits each read, not the whole. If that ever happens, presign the PUT
# and send it with an async client, which can be cancelled.
_upload_threads = ThreadPoolExecutor(16, thread_name_prefix="upload")


def _client(read_timeout_s: float, retries: int) -> BaseClient:
    """Make a boto3 client for S3_ENDPOINT: any S3-compatible server works. Its calls are thread-safe.

    Args:
        read_timeout_s (float): How long one attempt waits for the store's answer.
        retries (int): How many attempts may follow one that failed.

    Returns:
        BaseClient: The client.
    """
    return boto3.client(
        "s3",
        endpoint_url=config.S3_ENDPOINT,
        aws_access_key_id=config.S3_ACCESS_KEY,
        aws_secret_access_key=config.S3_SECRET_KEY,
        region_name="us-east-1",
        config=BotoConfig(
            signature_version="s3v4",
            s3={"addressing_style": "path"},
            connect_timeout=3,
            read_timeout=read_timeout_s,
            retries={"max_attempts": retries},
        ),
    )


@cache
def s3() -> BaseClient:
    """Return the client for everything but the uploads, made at the first call.

    Returns:
        BaseClient: A patient one.
    """
    return _client(read_timeout_s=10, retries=2)


@cache
def _uploader() -> BaseClient:
    """Return the client of the uploads: one attempt, so that its thread is free soon after STORE_LIMIT_S.

    Returns:
        BaseClient: Made by ensure_bucket(), at startup: boto3 cannot make two at once.
    """
    return _client(read_timeout_s=STORE_LIMIT_S, retries=0)


def ensure_bucket() -> None:
    """Create the photo bucket when it is not there, and get the client of the uploads ready. Blocking."""
    _uploader()
    try:
        s3().head_bucket(Bucket=config.S3_BUCKET)
    except ClientError:
        s3().create_bucket(Bucket=config.S3_BUCKET)
        log.info("created bucket %s", config.S3_BUCKET)


def image_key(session_id: UUID, ask_id: UUID, page: int) -> str:
    """Name a photo in the bucket. relay-rs/src/s3.rs builds the same name.

    The session comes first, so that deleting by prefix finds all its photos.

    Args:
        session_id (UUID): The session of the ask.
        ask_id (UUID): The ask.
        page (int): The place of the photo in the ask, from 1.

    Returns:
        str: `sessions/<session>/<ask>-<page>.jpg`.
    """
    return f"sessions/{session_id}/{ask_id}-{page}.jpg"


def _put(key: str, data: bytes) -> str:
    """Upload one photo. Blocking.

    Args:
        key (str): Its name in the bucket.
        data (bytes): The JPEG.

    Returns:
        str: Its SHA-256, in hexadecimal.

    Raises:
        BotoCoreError: The store cannot be reached, or does not answer.
        ClientError: It refused.
    """
    _uploader().put_object(Bucket=config.S3_BUCKET, Key=key, Body=data, ContentType="image/jpeg")
    return hashlib.sha256(data).hexdigest()


async def put_images(session_id: UUID, ask_id: UUID, images: list[bytes], stored: Sequence[dict] = ()) -> list[dict]:
    """Store the photos of an ask, one after the other, in STORE_LIMIT_S at most. Never raises.

    A photo that cannot be stored is logged and left out: an answer without its photo is still an answer. If the
    store kept one that was given up at the limit, the next try writes it again under the same name.

    Args:
        session_id (UUID): The session of the ask.
        ask_id (UUID): The ask.
        images (list[bytes]): The JPEGs, in page order.
        stored (Sequence[dict]): The pages that an earlier try stored, as below. They are not sent again.

    Returns:
        list[dict]: One {page, key, sha256, bytes} per stored photo, in page order, for asks.images.
    """
    by_page = {photo["page"]: photo for photo in stored}
    loop = asyncio.get_running_loop()
    try:
        async with asyncio.timeout(STORE_LIMIT_S):
            for page, data in enumerate(images, 1):
                if page in by_page:
                    continue
                key = image_key(session_id, ask_id, page)
                try:
                    sha256 = await loop.run_in_executor(_upload_threads, _put, key, data)
                    by_page[page] = {"page": page, "key": key, "sha256": sha256, "bytes": len(data)}
                except Exception as exc:
                    log.warning("ask %s: photo %d not stored: %s", ask_id, page, exc)
    except TimeoutError:
        log.warning("ask %s: photo %d and later not stored: no answer within %g s", ask_id, page, STORE_LIMIT_S)
    return [by_page[page] for page in sorted(by_page)]


async def get_image(key: str) -> bytes:
    """Read a photo back.

    Args:
        key (str): Its name in the bucket, from asks.images.

    Returns:
        bytes: The JPEG.

    Raises:
        ClientError: There is no such photo.
    """

    def get() -> bytes:
        """Download it. Blocking, so it runs on a thread.

        Returns:
            bytes: The JPEG.
        """
        return s3().get_object(Bucket=config.S3_BUCKET, Key=key)["Body"].read()

    return await asyncio.to_thread(get)


def delete_prefix(prefix: str) -> int:
    """Delete every object whose name starts like this. Blocking.

    Args:
        prefix (str): `sessions/<session>/` for the photos of one session.

    Returns:
        int: How many were deleted.
    """
    client, deleted = s3(), 0
    for page in client.get_paginator("list_objects_v2").paginate(Bucket=config.S3_BUCKET, Prefix=prefix):
        for obj in page.get("Contents", []):
            client.delete_object(Bucket=config.S3_BUCKET, Key=obj["Key"])
            deleted += 1
    return deleted


async def delete_photos(session_ids: list[UUID]) -> None:
    """Delete the photos of these sessions. The first failure is raised: the sessions after it keep theirs.

    Args:
        session_ids (list[UUID]): Sessions whose rows are already deleted.
    """
    for session_id in session_ids:
        await asyncio.to_thread(delete_prefix, f"sessions/{session_id}/")
