"""The token check (app/users.py) when another process changed the user: app.account and app.pair do."""

import asyncio
import uuid

from app import config, store, users
from in_process import run

from .helpers import bearer, me, one, secret, signup


def behind_the_back(client, user_id: str, change: str) -> None:
    """Change a user's row as app.account and app.pair do from their own process: nobody calls forget().

    Args:
        client (TestClient): The relay, in process.
        user_id (str): The user's id.
        change (str): The assignments of the update.
    """
    assert one(client, f"update users set {change} where id = %s returning id", (user_id,))


def count_reads(monkeypatch) -> list:
    """Write down every read of a user's row.

    Args:
        monkeypatch (pytest.MonkeyPatch): Wraps `get_user`.

    Returns:
        list: The user ids read so far, in order. It grows while the test runs.
    """
    reads, real = [], store.accounts.get_user

    async def counted(user_id):
        """Note the read, then do it, a little late.

        Args:
            user_id (uuid.UUID): The user looked up.

        Returns:
            dict | None: The row, as `get_user` gives it.
        """
        reads.append(user_id)
        await asyncio.sleep(0.02)  # long enough for requests that came together to pile up behind it
        return await real(user_id)

    monkeypatch.setattr(store.accounts, "get_user", counted)
    return reads


def test_a_new_token_made_by_another_process_works_on_the_next_request(client, monkeypatch):
    """A refused token makes the relay look at the row again, at most once a second per user.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Counts the reads.
    """
    user = signup(client)
    uid = uuid.UUID(user.id)
    assert me(client, user.token).status_code == 200  # the token check now remembers version 1 for 30 s
    reads = count_reads(monkeypatch)
    behind_the_back(client, user.id, "token_version = token_version + 1")
    new = secret(config.make_token(uid, 2))
    assert me(client, new).status_code == 200 and reads == [uid]  # not 30 s later: the refusal made the relay look
    assert me(client, user.token).status_code == 401  # and what it read killed the old token
    assert me(client, new).status_code == 200 and reads == [uid]

    # A flood of tokens that will never verify costs one read a second, not one each.
    forged = bearer(f"{uid.hex}.{'0' * 64}")
    for _ in range(200):
        assert client.get("/v1/me", headers=forged).status_code == 401
    assert reads == [uid]
    users._rechecked[uid] -= users.RECHECK_EVERY_S  # a second later
    for _ in range(50):
        assert client.get("/v1/me", headers=forged).status_code == 401
    assert reads == [uid, uid]
    assert me(client, new).status_code == 200 and list(users._rechecked) == [uid]


def test_requests_that_arrive_together_share_the_one_new_read(client, monkeypatch):
    """A hundred requests with the new token wait for one read, and all get in.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Counts the reads.
    """
    user = signup(client)
    uid = uuid.UUID(user.id)
    assert me(client, user.token).status_code == 200
    behind_the_back(client, user.id, "token_version = token_version + 1")
    new = "Bearer " + secret(config.make_token(uid, 2))
    reads = count_reads(monkeypatch)

    async def together():
        """Check the new token a hundred times at once, on the relay's event loop.

        Returns:
            list[users.User]: Who each check said it was.
        """
        return await asyncio.gather(*(users.current_user(new) for _ in range(100)))

    assert run(client, together) == [users.User(uid, f"acct-{uid.hex[:8]}")] * 100 and reads == [uid]


def test_disable_waits_for_the_remembered_row_and_enable_does_not(client, monkeypatch):
    """Only a refusal makes the relay doubt the row it remembers, so the two directions differ.

    Args:
        client (TestClient): The relay, in process.
        monkeypatch (pytest.MonkeyPatch): Counts the reads.
    """
    name = "pair-" + uuid.uuid4().hex[:8]
    row = run(client, store.accounts.upsert_user, name)
    uid, token = row["id"], secret(config.make_token(row["id"], row["token_version"]))
    assert me(client, token).status_code == 200
    behind_the_back(client, str(uid), "revoked_at = now()")
    # ponytail (users.py): nothing makes the relay doubt a token its remembered row accepts, so a
    # disable from the command line takes up to 30 s.
    assert me(client, token).status_code == 200
    at, remembered = users._user_cache[uid]
    users._user_cache[uid] = (at - users.USER_CACHE_S, remembered)  # 30 s later
    reads = count_reads(monkeypatch)
    assert me(client, token).status_code == 401 and reads == [uid]
    assert me(client, token).status_code == 401 and reads == [uid, uid]  # refused by a remembered row: one more look
    assert me(client, token).status_code == 401 and reads == [uid, uid]  # and no third inside the second
    behind_the_back(client, str(uid), "revoked_at = null")
    assert me(client, token).status_code == 401  # still inside that second
    users._rechecked[uid] -= users.RECHECK_EVERY_S
    assert me(client, token).status_code == 200 and reads == [uid] * 3  # enabled: the next look says so, not 30 s later
    assert me(client, token).status_code == 200 and reads == [uid] * 3
