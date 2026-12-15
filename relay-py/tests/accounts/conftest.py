"""The fixtures of the account tests. They hold for this folder and for nothing outside it.

The same app, database and bucket as test_api.py: `client` is in the conftest.py one folder up.
No network: Apple and Google are a stand-in on 127.0.0.1 (identity_providers.py), and so is Supabase
(supabase_project.py).
"""

import logging
from pathlib import Path

import pytest

from app import config, signin, users
from app.routes import accounts

from .helpers import LOG
from .identity_providers import AUDIENCE, KEY, SMALL_KEY, KeyServer, jwk
from .supabase_project import SupabaseProject

HERE = Path(__file__).parent


def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    """Run test_log.py after the other account tests, however the files are named or given.

    Its last test reads the log of all of them.

    pytest looks for a function of this name and calls it once, when all the tests are collected and none has run. It
    only touches the places that the account tests have in the run, so the tests of other folders keep theirs. By the
    alphabet `test_log.py` would come before `test_passkeys.py`, and what the later files log would never be searched.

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

        The `logging` module calls this for each line that reaches the root logger while `log_of_the_run` is at work. A
        line may come from the relay's event loop (the thread that serves all the requests in turn), from one of its
        other threads, or from the test itself. `logging` takes a lock around each call, so the lines are added one at a
        time. Later some tests look for a line of theirs in `LOG`, and `test_log.py` searches all of it.

        Args:
            record (logging.LogRecord): What was logged.
        """
        LOG.append(self.format(record))


@pytest.fixture(scope="package", autouse=True)
def log_of_the_run():
    """Keep every log line of the account tests in LOG, from the first test to the last.

    A fixture is something that pytest prepares for tests and clears away afterwards. This one starts by itself with the
    first account test and ends after the last, and no test has to ask for it. In between every line that the process
    logs also goes to `LOG`, through a `_Collector` on the root logger, where the lines of all the other loggers arrive.
    Tests compare single lines, and `test_log.py` looks in it for everything that went through `secret`.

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

    It runs by itself before each account test, ahead of `providers`. The relay keeps these things in the memory of the
    process, and all the tests share one relay, the fixture `client`, so what one test leaves there would meet the next.
    Some tests count on the empty start: they compare the number of fetches or of spent challenges with what they did
    themselves. scrypt is the hash for passwords, slow on purpose, and most of the tests sign somebody up: the low cost
    keeps the run short.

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

    Only `providers` asks for this, so the server starts with the first test that needs Apple or Google. From then on it
    answers on threads of its own, beside the relay and the tests, until the last account test is over. One server is
    enough for all of them, because `providers` sets its state back before each test.

    Yields:
        KeyServer: Where `providers` sends the relay for the keys.
    """
    server = KeyServer()
    yield server
    server.httpd.shutdown()


@pytest.fixture
def providers(monkeypatch, key_server):
    """Switch Apple and Google sign-in on, their keys served from 127.0.0.1.

    A test that asks for this gets it after `cheap_and_clean`, so the relay holds no keys yet and its first sign-in
    fetches them from the `key_server`. The relay reads the settings of a provider again at every such sign-in, which is
    why changing them here is enough. The call of `config.check` is the one that the relay makes when it starts: the
    stand-in has to pass it too. After the test pytest puts the old settings back, and both providers are off again.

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


@pytest.fixture(scope="package")
def supabase_project():
    """Start the stand-in for a Supabase project, one for all the account tests.

    Only `project` asks for this, so the stand-in starts with the first test that needs Supabase and serves every later
    one, until the account tests end. It answers on threads of its own beside the relay and the test, so the relay's
    question from its thread and the test's own request can both be under way. One server is enough, because `project`
    calls `forget` before each test. `test_web.py` starts a server of its own for the browser.

    Yields:
        SupabaseProject: Where `project` sends the relay to ask who signs in.
    """
    server = SupabaseProject()
    yield server
    server.httpd.shutdown()


@pytest.fixture
def project(monkeypatch, supabase_project):
    """Switch Supabase sign-in on, the project played from 127.0.0.1.

    A test that asks for this gets an empty project and a relay that knows its address: `/v1/auth/config` names it, and
    `supabase` asks it. The relay reads `SUPABASE_AUTH_URL` and `SUPABASE_KEY` at every request, which is why patching
    them is enough; `config.check` runs as the relay runs it at its start, and the stand-in must pass it. After the test
    `monkeypatch` puts the settings back, and Supabase is off again for the next one.

    Args:
        monkeypatch (pytest.MonkeyPatch): Sets the address of the project and its key.
        supabase_project (SupabaseProject): The local server. It starts afresh.

    Returns:
        SupabaseProject: The same server: a test signs people in there, or takes it down.
    """
    supabase_project.forget()
    monkeypatch.setattr(config, "SUPABASE_AUTH_URL", supabase_project.url)
    monkeypatch.setattr(config, "SUPABASE_KEY", supabase_project.KEY)
    config.check()
    return supabase_project
