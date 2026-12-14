"""Password hashes: scrypt, on threads of its own, with a short queue in front."""

from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import secrets
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor

SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P = 15, 8, 3  # what a new hash costs: about 0.2 s and 32 MiB. Tests lower it.
HASH_WORKERS, HASH_QUEUE = 2, 8

# scrypt gets threads of its own: on the default pool, sign-ins would wait behind photo uploads
# and embeddings, and those behind sign-ins.
_hash_pool = ThreadPoolExecutor(max_workers=HASH_WORKERS, thread_name_prefix="scrypt")
_hashing = 0  # hashes running or waiting. Only the event loop touches it.


class Busy(Exception):
    """HASH_QUEUE hashes already wait for a worker: answer 429 `busy`, do not queue one more."""


def _scrypt(password: str, salt: bytes, log_n: int, r: int, p: int) -> bytes:
    """Compute one scrypt hash. Blocking: only on the hash threads.

    Args:
        password (str): Normalised.
        salt (bytes): 16 bytes, stored with the hash.
        log_n (int): The cost, as log2 of scrypt's n.
        r (int): scrypt's block size.
        p (int): scrypt's parallelism.

    Returns:
        bytes: The 32 bytes of the hash.
    """
    n = 1 << log_n
    # maxmem: OpenSSL's default (32 MiB) is just under what n = 2^15, r = 8 needs.
    return hashlib.scrypt(
        password.encode("utf-8", "surrogatepass"),
        salt=salt,
        n=n,
        r=r,
        p=p,
        dklen=32,
        maxmem=2 * 128 * n * r + (1 << 20),
    )


def _b64(data: bytes) -> str:
    """Encode bytes for a stored hash: standard base64, with padding.

    Args:
        data (bytes): The salt or the hash.

    Returns:
        str: The text between two `$`.
    """
    return base64.b64encode(data).decode()


def _stored(text: str | None) -> tuple[int, int, int, bytes, bytes] | None:
    """Take a stored hash apart, `scrypt$<log2 n>$<r>$<p>$<salt b64>$<hash b64>`: its cost travels with it.

    Args:
        text (str | None): users.password_hash. None: no such account, or one without a password.

    Returns:
        tuple[int, int, int, bytes, bytes] | None: log2 n, r, p, salt, hash. None: no hash, or not one in this form.
    """
    try:
        scheme, log_n, r, p, salt, key = (text or "").split("$")
        return (
            (int(log_n), int(r), int(p), base64.b64decode(salt), base64.b64decode(key)) if scheme == "scrypt" else None
        )
    except ValueError:
        return None


def _hash_password(password: str) -> str:
    """Hash a password with a new salt, at today's cost. Blocking.

    Args:
        password (str): Normalised.

    Returns:
        str: The string _stored() reads.
    """
    salt = secrets.token_bytes(16)
    key = _scrypt(password, salt, SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P)
    return f"scrypt${SCRYPT_LOG_N}${SCRYPT_R}${SCRYPT_P}${_b64(salt)}${_b64(key)}"


def _check_password(password: str, stored: str | None) -> bool:
    """Check a password with one scrypt, always. Blocking.

    Without a stored hash (no such account, or an account without a password) a dummy is computed: "unknown" must
    cost what "wrong" costs.

    Args:
        password (str): Normalised.
        stored (str | None): The stored hash, if there is one.

    Returns:
        bool: Whether it is the password.
    """
    parsed = _stored(stored)
    if parsed is None:
        _scrypt(password, bytes(16), SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P)
        return False
    log_n, r, p, salt, key = parsed
    return hmac.compare_digest(_scrypt(password, salt, log_n, r, p), key)


def needs_rehash(stored: str) -> bool:
    """Say whether a hash was made below today's cost: the login that just verified it stores a new one.

    Args:
        stored (str): The stored hash.

    Returns:
        bool: True when one of its three parameters is lower than today's, or it cannot be read.
    """
    parsed = _stored(stored)
    return parsed is None or parsed[0] < SCRYPT_LOG_N or parsed[1] < SCRYPT_R or parsed[2] < SCRYPT_P


def hash_queue_full() -> bool:
    """Say whether the next hash would be refused. Asked before a guess is counted, so a busy relay uses none up.

    Returns:
        bool: True when every worker is taken and HASH_QUEUE hashes wait.
    """
    return _hashing >= HASH_WORKERS + HASH_QUEUE


async def _on_hash_pool[T](work: Callable[..., T], *args: object) -> T:
    """Run blocking work on the hash threads, counted in `_hashing` as long as the caller waits for it.

    Args:
        work (Callable[..., T]): What to run.
        *args (object): Its arguments.

    Returns:
        T: What it returned.

    Raises:
        Busy: The queue is full. Nothing was started.
    """
    global _hashing
    if hash_queue_full():
        raise Busy
    _hashing += 1
    try:
        return await asyncio.get_running_loop().run_in_executor(_hash_pool, work, *args)
    finally:
        _hashing -= 1


async def hash_password(password: str) -> str:
    """Hash a new password.

    Args:
        password (str): Normalised (validation.new_password).

    Returns:
        str: The string to store, its cost included.

    Raises:
        Busy: The queue is full.
    """
    return await _on_hash_pool(_hash_password, password)


async def check_password(password: str, stored: str | None) -> bool:
    """Check a password against the stored hash. Costs one hash even when there is none.

    Args:
        password (str): Normalised (validation.nfkc).
        stored (str | None): users.password_hash. None: no such account, or one without a password.

    Returns:
        bool: Whether they match.

    Raises:
        Busy: The queue is full.
    """
    return await _on_hash_pool(_check_password, password, stored)
