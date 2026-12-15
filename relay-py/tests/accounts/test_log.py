"""The log holds ids, statuses and timings, never what was typed or handed out.

conftest.py runs this file after the other account tests: the last test reads the log of them all.
"""

import logging
import uuid

from .authenticator import passkey_challenge, passkey_login, with_passkey
from .helpers import (
    CODE,
    LOG,
    RFC7636_CHALLENGE,
    RFC7636_VERIFIER,
    ROTATE,
    SECRETS,
    app_code,
    delete_account,
    exchange,
    invite,
    login,
    new_email,
    new_password,
    refused,
    reset,
    secret,
    signed_in,
    signup,
    stored_code,
)
from .identity_providers import OTHER_KEY, fresh_nonce, id_token, make_claims, sign_in_with


def test_the_access_log_drops_the_query_however_uvicorn_sets_up_its_logging():
    """The words of a search never reach the access log.

    uvicorn's access line carries the request target, and the query of GET /v1/search is the words
    someone typed. The filter is on the logger: it holds when uvicorn configured logging before it
    imported the app (the command line) and when it does so afterwards (uvicorn.run(app)).

    Neither the relay nor the database is needed. `app/main.py` puts the filter `NoQueryInAccessLog` on the logger of
    uvicorn, the server that runs the relay, as soon as it is imported. The test sends lines through `access` and
    catches them with `Seen`, first with the logging as it is, then after uvicorn has set up its own. The logger belongs
    to the whole process, so at the end it gets back the handlers and the level it had.
    """
    import logging.config

    import uvicorn.config

    logger, seen = logging.getLogger("uvicorn.access"), []

    class Seen(logging.Handler):
        """Keeps the access lines as they would be printed."""

        def emit(self, record: logging.LogRecord) -> None:
            """Keep one line.

            The `logging` module calls this when `access` has written a line. The filter sits on the logger itself,
            before any handler, so the query is already gone when the line arrives here. At the end the test compares
            all that `seen` holds with the lines it expects.

            Args:
                record (logging.LogRecord): The access line, past the filter.
            """
            seen.append(record.getMessage())

    def access(target: str) -> None:
        """Log a request with the call uvicorn makes for every one (h11_impl, httptools_impl).

        In each round the test logs a search, whose words have to disappear, and a path without a query, which has to
        stay as it is. The pieces go out as separate arguments, the way uvicorn passes them, because the filter shortens
        those and not the finished line. `Seen.emit` then receives what is left.

        Args:
            target (str): The path and its query.
        """
        logger.info('%s - "%s %s HTTP/%s" %d', "127.0.0.1:50000", "GET", target, "1.1", 200)

    before = logger.handlers[:], logger.propagate, logger.level
    try:
        for configure in (lambda: None, lambda: logging.config.dictConfig(uvicorn.config.LOGGING_CONFIG)):
            configure()
            handler = Seen()
            logger.addHandler(handler)
            logger.setLevel(logging.INFO)
            access("/v1/search?q=la+capitale+de+l%27Australie&k=5")
            access("/v1/sessions")
            logger.removeHandler(handler)
    finally:
        logger.handlers[:], logger.propagate = before[0], before[1]
        logger.setLevel(before[2])
    assert (
        seen
        == ['127.0.0.1:50000 - "GET /v1/search HTTP/1.1" 200', '127.0.0.1:50000 - "GET /v1/sessions HTTP/1.1" 200'] * 2
    )


def test_the_log_of_the_whole_run_holds_none_of_the_secrets(client, providers):
    """No secret the account tests typed or were handed is in the log of the run.

    It makes a run of its own first, so that it means something alone too: every kind of secret goes
    through once.

    `pytest_collection_modifyitems` has put this at the end, so by now `LOG` holds the lines of all the account tests
    and `SECRETS` what they typed or received. The round it adds goes through a sign-up, Google, a passkey and the app
    codes, with a few refusals, a sign-out everywhere and a deletion in between. Before the search it makes sure that
    both lists are well filled, since a search in an empty log would find nothing either. Then every secret is looked
    for in the whole text. Last of all one is logged on purpose, to see that the search does find it, and is taken out
    again.

    Args:
        client (TestClient): The relay, in process.
        providers (KeyServer): Apple and Google, switched on and played by a local server.
    """
    user = signup(client)
    refused(login(client, user.email, new_password()), 401, "invalid_credentials")
    refused(
        reset(client, user.email, stored_code(client, "reset", email=new_email()), new_password()), 403, "code_invalid"
    )
    nonce = fresh_nonce(client)
    refused(
        sign_in_with(client, "apple", id_token(make_claims("apple", nonce), key=OTHER_KEY), nonce), 401, "invalid_token"
    )
    google = signed_in(
        sign_in_with(client, "google", id_token(make_claims("google", nonce)), nonce, invite_code=invite(client)),
        created=True,
    )
    signed_in(client.post(ROTATE, headers=google.headers))
    _, key = with_passkey(client, user)
    secret(key.credential_id)
    signed_in(passkey_login(client, key.get(passkey_challenge(client))), passkeys=1)
    signed_in(exchange(client, app_code(client, user.headers)["code"]), passkeys=1)
    signed_in(
        exchange(client, app_code(client, user.headers, RFC7636_CHALLENGE)["code"], secret(RFC7636_VERIFIER)),
        passkeys=1,
    )
    assert delete_account(client, user.token, user.password).status_code == 204

    text = "\n".join(LOG)
    lines = [line for line in LOG if line.startswith("INFO relay.accounts auth route=")]
    assert len(lines) >= 8 and len(SECRETS) >= 20
    assert f"INFO relay.accounts auth route=email_signup status=201 user={user.id}" in LOG  # ids and statuses are there
    assert "INFO relay.accounts auth route=email_login status=401 user=- code=invalid_credentials" in LOG
    assert f"INFO relay.accounts auth route=delete status=204 user={user.id}" in LOG
    kinds = {
        "email": user.email,
        "password": user.password,
        "nonce": nonce,
        "token": user.token,
        "signature": user.token.split(".")[1],
    }
    assert all(value in SECRETS for value in kinds.values())
    assert any(CODE.fullmatch(value) for value in SECRETS) and any(value.startswith("eyJ") for value in SECRETS)
    leaked = sorted(value for value in SECRETS if value and value in text)
    assert leaked == [], f"{len(leaked)} secret(s) in the log"
    assert "@example.org" not in text  # no email at all, known to this file or not

    # The check itself: a secret that is logged is found.
    canary = secret("canary-" + uuid.uuid4().hex)
    logging.getLogger("relay.accounts").info("auth route=canary user=%s", canary)
    assert [value for value in SECRETS if value in "\n".join(LOG)] == [canary]
    SECRETS.discard(canary)
    LOG.pop()
