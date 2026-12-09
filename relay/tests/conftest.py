"""What the in-process test modules share: ONE app with ONE lifespan for the whole run.

test_api.py and test_accounts.py both drive `main.app` through a TestClient. Two clients alive
at once would be two lifespans on two event loops, fighting over `store.pool`.
"""
import os

# empty = "not set": a developer's .env switches no sign-in provider on, in this process or in a
# relay that a test starts (it inherits this environment). Before anything imports the app.
os.environ.update({"GOOGLE_CLIENT_ID": "", "APPLE_BUNDLE_ID": "", "GOOGLE_JWKS_URL": "", "APPLE_JWKS_URL": ""})

import pytest  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

import test_api  # noqa: E402  (sets the rest of the environment, then imports the app)


@pytest.fixture(scope="session")
def client():
    test_api._fresh_database()
    with TestClient(test_api.main.app) as test_client:
        yield test_client
