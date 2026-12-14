"""The fixtures of the account tests. They hold for this folder and for nothing outside it.

The same app, database and bucket as test_api.py: `client` is in the conftest.py one folder up.
No network: Apple and Google are a stand-in on 127.0.0.1 (identity_providers.py).
"""

import logging
from pathlib import Path

import pytest

from app import config, signin, users
from app.routes import accounts

from .helpers import LOG
from .identity_providers import AUDIENCE, KEY, SMALL_KEY, KeyServer, jwk

HERE = Path(__file__).parent


def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    """Run test_log.py after the other account tests, however the files are named or given.

    Its last test reads the log of all of them.

    Args:
        items (list[pytest.Item]): Every test of the run, reordered in place.
    """
    places = [at for at, item in enumerate(items) if item.path.parent == HERE]
    log_last = sorted((items[at] for at in places), key=lambda item: item.path.name == "test_log.py")
    for at, item in zip(places, log_last):
        items[at] = item


class _Collector(logging.Handler):
    """Adds every line the process logs to LOG."""

    def emit(self, record: logging.LogRecord) -> None:
        """Keep one line, with the traceback when there is one.

        Args:
            record (logging.LogRecord): What was logged.
        """
        LOG.append(self.format(record))


@pytest.fixture(scope="package", autouse=True)
def log_of_the_run():
    """Keep every log line of the account tests in LOG, from the first test to the last.

    Yields:
        None: While the tests of this folder run.
    """
    handler, root = _Collector(), logging.getLogger()
    handler.setFormatter(logging.Formatter("%(levelname)s %(name)s %(message)s"))
    level = root.level
    root.addHandler(handler)
    root.setLevel(logging.INFO)  # what the relay prints in service (main.py: basicConfig)
    yield
    root.removeHandler(handler)
    root.setLevel(level)


@pytest.fixture(autouse=True)
def cheap_and_clean(monkeypatch):
    """Make scrypt cheap, and leave nothing from the test before.

    Cleared: the counted guesses, the spent nonces, the key sets, the token re-reads.

    Args:
        monkeypatch (pytest.MonkeyPatch): Lowers the cost and the wait for the length of the test.
    """
    monkeypatch.setattr(signin.passwords, "SCRYPT_LOG_N", 4)
    monkeypatch.setattr(accounts.me, "SWEEP_AFTER_S", 0.0)  # in service 150 s: no test leaves a sweep waiting that long
    signin.throttle._attempts.clear()
    signin.challenges._spent.clear()
    users._rechecked.clear()
    for provider in signin.id_tokens._key_sets:
        signin.id_tokens._key_sets[provider] = signin.id_tokens.KeySet()


@pytest.fixture(scope="package")
def key_server():
    """Start the stand-in for Apple and Google, one for all the account tests.

    Yields:
        KeyServer: Where `providers` sends the relay for the keys.
    """
    server = KeyServer()
    yield server
    server.httpd.shutdown()


@pytest.fixture
def providers(monkeypatch, key_server):
    """Switch Apple and Google sign-in on, their keys served from 127.0.0.1.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets the two audiences and the two key-set addresses.
        key_server (KeyServer): The local server. Its keys, its count of visits and its failures start afresh.

    Returns:
        KeyServer: The same server: a test changes its keys, counts its visits or takes it down.
    """
    key_server.keys = {
        "apple": [jwk(KEY, "k1"), jwk(SMALL_KEY, "k-small")],
        "google": [jwk(KEY, "k1"), jwk(SMALL_KEY, "k-small")],
    }
    key_server.hits, key_server.down, key_server.body = {"apple": 0, "google": 0}, False, None
    monkeypatch.setattr(config, "APPLE_BUNDLE_ID", AUDIENCE["apple"])
    monkeypatch.setattr(config, "GOOGLE_CLIENT_ID", AUDIENCE["google"])
    monkeypatch.setattr(config, "APPLE_JWKS_URL", key_server.url("apple"))
    monkeypatch.setattr(config, "GOOGLE_JWKS_URL", key_server.url("google"))
    config.check()
    return key_server
