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
    """Too much waits already (HASH_QUEUE hashes, questions to Supabase): answer 429 `busy`, do not queue one more."""


def _scrypt(password: str, salt: bytes, log_n: int, r: int, p: int) -> bytes:
    """Compute one scrypt hash. Blocking: only on the hash threads.

    `_hash_password` calls it for a new hash at today's cost, `_check_password` at the cost that a stored hash names. It
    always runs on one of the two threads of `_hash_pool`, never on the event loop, so other requests are not held up
    while a password is hashed. The tests lower `SCRYPT_LOG_N` in `cheap_and_clean`, so that their many sign-ups stay
    quick.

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

    Only `_hash_password` writes with it; `_stored` reads the same text back with `base64.b64decode`. Standard base64
    never uses a `$`, so the parts of a stored hash cannot run into each other.

    Args:
        data (bytes): The salt or the hash.

    Returns:
        str: The text between two `$`.
    """
    return base64.b64encode(data).decode()


def _stored(text: str | None) -> tuple[int, int, int, bytes, bytes] | None:
    """Take a stored hash apart, `scrypt$<log2 n>$<r>$<p>$<salt b64>$<hash b64>`: its cost travels with it.

    `_check_password` reads a hash with it before the comparison, and `needs_rehash` to compare its cost with today's.
    Because the parameters are read from the stored text, raising `SCRYPT_LOG_N` locks nobody out: an older hash still
    checks at its own cost, and the next login replaces it.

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

    `hash_password` runs it on a thread of `_hash_pool` for every new password: a sign-up, a reset, a change, and the
    rehash after a login. The text it returns goes into `users.password_hash` through `create_account`, `reset_password`
    or `set_password`.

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

    `check_password` runs it on a thread of `_hash_pool`, for a login and for the current password asked again.
    `hmac.compare_digest` takes as long however much of the hash matches, so the time of a reply tells nothing either.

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

    In the relay only `email_login` asks this, after the password has proved right and while it is still in hand. A True
    there makes the login hash the password again at today's cost and store it with `set_password`, without moving the
    token version, so nobody is signed out by a raised cost.

    Args:
        stored (str): The stored hash.

    Returns:
        bool: True when one of its three parameters is lower than today's, or it cannot be read.
    """
    parsed = _stored(stored)
    return parsed is None or parsed[0] < SCRYPT_LOG_N or parsed[1] < SCRYPT_R or parsed[2] < SCRYPT_P


def hash_queue_full() -> bool:
    """Say whether the next hash would be refused. Asked before a guess is counted, so a busy relay uses none up.

    `gate` asks it before a guess is counted, and `email_reset` before it looks at a code; `_on_hash_pool` asks again at
    the moment a hash would start. Between `gate` and the hash of a login nothing else runs, so a guess that was counted
    is never turned away as busy. `_hashing` changes only on the event loop, so the answer needs no lock.

    Returns:
        bool: True when every worker is taken and HASH_QUEUE hashes wait.
    """
    return _hashing >= HASH_WORKERS + HASH_QUEUE


async def _on_hash_pool[T](work: Callable[..., T], *args: object) -> T:
    """Run blocking work on the hash threads, counted in `_hashing` as long as the caller waits for it.

    `hash_password` and `check_password` send their work through here. `_hashing` counts a hash from the moment it is
    queued until the caller has its answer, on the event loop alone: two workers compute while up to eight wait. A full
    queue refuses at once with `Busy` instead of letting requests pile up behind the hashes.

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

    `hash_password` in `routes/accounts/common.py` calls this for a sign-up, a reset and a new password, and
    `email_login` directly for a rehash. The work goes to a thread of `_hash_pool` through `_on_hash_pool`, and the
    caller waits while the event loop serves other requests.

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

    `check_password` in `routes/accounts/common.py` calls this for `email_login` and for `check_current_password`, after
    `gate` has counted the guess. The work goes to a thread of `_hash_pool`, so the event loop serves other requests
    while the password is compared.

    Args:
        password (str): Normalised (validation.nfkc).
        stored (str | None): users.password_hash. None: no such account, or one without a password.

    Returns:
        bool: Whether they match.

    Raises:
        Busy: The queue is full.
    """
    return await _on_hash_pool(_check_password, password, stored)
