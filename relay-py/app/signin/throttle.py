"""Guesses: five wrong secrets in a quarter of an hour, then this email or this user has to wait."""

from __future__ import annotations

import math
import time

THROTTLE_ATTEMPTS, THROTTLE_WINDOW_S, THROTTLE_KEYS = 5, 15 * 60.0, 10_000

# ponytail: in memory, so one uvicorn worker, and a restart forgets every count. A table in
# Postgres if the relay ever runs several workers.
# No global counter on purpose: it would be a switch anyone could flip to lock everybody out.
_attempts: dict[str, list[float]] = {}  # key -> when its counted attempts happened (time.monotonic)


def throttled(key: str) -> int:
    """Count one attempt for a key and say how long it must wait.

    Counted before the secret is checked, cleared by `unthrottle` when it was right: guesses sent in parallel
    cannot outrun the limit.

    In the relay only `gate` calls this, for `email_login` with the email and for `check_current_password` with the
    user's id. `_attempts` lives in the memory of this process: the Rust relay in front passes these routes on and
    counts nothing, and a restart forgets every count. The wait it returns goes out as `Retry-After`, from which the
    page and the app tell the person how many minutes are left.

    Args:
        key (str): A normalised email, or a user id.

    Returns:
        int: 0 when the attempt may go on, else the seconds to wait. An attempt that must wait is not counted.
    """
    now = time.monotonic()
    recent = [at for at in _attempts.get(key, ()) if now - at < THROTTLE_WINDOW_S]
    if len(recent) >= THROTTLE_ATTEMPTS:
        return max(1, math.ceil(recent[0] + THROTTLE_WINDOW_S - now))
    if key not in _attempts and len(_attempts) >= THROTTLE_KEYS:
        for stale in [k for k, times in _attempts.items() if now - times[-1] >= THROTTLE_WINDOW_S]:
            del _attempts[stale]
        if len(_attempts) >= THROTTLE_KEYS:
            # ponytail: the oldest key is dropped. Filling the table to free one key takes 10 000
            # requests that each cost a hash: slower than waiting out the window.
            del _attempts[next(iter(_attempts))]
    _attempts[key] = [*recent, now]
    return 0


def unthrottle(key: str) -> None:
    """Start a key from zero again: the secret was right.

    `email_login` calls this after a right password, `check_current_password` after a right current password, and
    `email_reset` after a good reset, which is the way out of a locked email. Only the key that was right is cleared;
    the other addresses and users keep their counts.

    Args:
        key (str): The key given to throttled().
    """
    _attempts.pop(key, None)
