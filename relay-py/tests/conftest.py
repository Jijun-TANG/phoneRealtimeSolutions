"""What every test module gets: the test environment, and ONE app with ONE lifespan for the whole run.

test_api.py and the account tests both drive `main.app` through a TestClient. Two clients alive
at once would be two lifespans on two event loops, fighting over `store.db.pool`.
"""

import pytest
from fastapi.testclient import TestClient

pytest.register_assert_rewrite("harness", "in_process", "accounts")  # their asserts say what they compared, as a test's

import harness  # noqa: E402  (before the app: it sets the environment the app reads)
from app import main  # noqa: E402


@pytest.fixture(scope="session")
def client():
    """The relay, in process: one TestClient on an emptied database, for the whole run.

    The first test that asks for this starts the app, and all later ones of `test_api.py` and of the folder `accounts`
    get the same one. Opening it runs `lifespan` in `app/main.py`: the migrations, the database pool, the photo bucket,
    then the background task of `embed_missing`. From then on the app lives on an event loop, the loop that runs all its
    async code, in a thread of its own beside the tests. A test that needs the pool or another async part of the app
    reaches that loop through `run` in `in_process.py`. When all tests are done, leaving the `with` lets `lifespan`
    close the pool again.

    Yields:
        TestClient: Open, with the app's lifespan running.
    """
    harness.fresh_database()
    with TestClient(main.app) as test_client:
        yield test_client
