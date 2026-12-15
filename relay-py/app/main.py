"""AskRelay relay: the application. See docs/BUILD_PLAN.md §4.3 and §6.

The routes are in routes/, the ask itself in asks/, the token check in users.py.
"""

from __future__ import annotations

import asyncio
import logging
import time
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from pathlib import Path

from fastapi import FastAPI
from fastapi.responses import FileResponse
from starlette.types import ASGIApp, Receive, Scope, Send

from . import config, llm, store
from .background import spawn
from .routes import accounts, asks, practice, questions, sessions, system

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s %(message)s")
log = logging.getLogger("relay")
WEB = Path(__file__).parent / "web" / "index.html"
# The page is never shown inside another site's frame, where a click could be steered.
PAGE_HEADERS = {"X-Frame-Options": "DENY", "Content-Security-Policy": "frame-ancestors 'none'"}


class NoQueryInAccessLog(logging.Filter):
    """Cuts the query out of uvicorn's access line.

    The line carries the request target as it came, and what follows `?` can be the words of a search
    (GET /v1/search?q=…). Question text is never logged: the line keeps the method, the path and the
    status. Installed on the logger itself, so it holds however uvicorn is started and whatever
    handlers its log configuration sets.
    """

    def filter(self, record: logging.LogRecord) -> bool:
        """Cut every text argument of a log line at its first `?`.

        Nobody here calls it by name. The filter is hung on uvicorn's logger while `main.py` is imported, before the
        first request, and from then on Python's logging runs it for every line, ahead of the handlers that print. Such
        a line is written when a reply begins, so for an ask it comes long before the stream has ended. The line with
        the status and the times of an ask is written by `run_ask` to another logger, `relay`, and does not pass here.

        Args:
            record (logging.LogRecord): One access line, changed in place.

        Returns:
            bool: Always True: the line is shortened, never dropped.
        """
        # uvicorn's arguments: client address, method, path with query, HTTP version, status.
        if isinstance(record.args, tuple):
            record.args = tuple(arg.partition("?")[0] if isinstance(arg, str) else arg for arg in record.args)
        return True


logging.getLogger("uvicorn.access").addFilter(NoQueryInAccessLog())


class Arrival:
    """Stamps the moment a request's headers arrive, before the body is read or parsed.

    A handler only starts once the upload is parsed and the token checked, so a clock started
    there (overhead_ms) cannot see that part. pre_model_us starts here.
    """

    def __init__(self, inner: ASGIApp) -> None:
        """Wrap the next layer of the application.

        `app.add_middleware(Arrival)` only registers the class. Starlette, the library under FastAPI, makes the one
        object of it at the first message that reaches the application, and that is the start of the relay. What it gets
        as `inner` leads on to the routers, and `__call__` hands every request over to it.

        Args:
            inner (ASGIApp): What answers the request.
        """
        self.inner = inner

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        """Stamp an HTTP request and pass it on.

        Every request comes through here before FastAPI has read a byte of its body and before `current_user` looks at
        the token. Later `create_ask` takes the stamp out of the scope, the dictionary that describes the request, and
        `run_ask` measures `pre_model_us` from it up to the model call. Each request has a scope of its own, so asks
        that arrive together cannot mix up their clocks. The messages about the start and the stop of the relay pass
        here too, without a stamp.

        Args:
            scope (Scope): The request. `askrelay.t_in` (time.perf_counter(), in seconds) is added for the ask route.
            receive (Receive): Passed on as it is.
            send (Send): Passed on as it is.
        """
        if scope["type"] == "http":
            scope["askrelay.t_in"] = time.perf_counter()
        await self.inner(scope, receive, send)


async def embed_missing() -> None:
    """Embed the questions that have no vector yet: at startup, then every EMBED_EVERY_S seconds.

    Questions stored by the Rust relay arrive without an embedding: this relay fills them in. A pass that
    fails is logged, and the next one tries again.

    `lifespan` starts this as a task of its own once the database is open, and cancels it when the relay stops. Each
    round is one call of `backfill_embeddings`, which also takes up the questions that `embed_questions` failed on after
    an ask. Asks and searches run on beside it: between two rounds it only sleeps, and the model works on a thread. The
    pause decides how soon the route `search` can find a question that the Rust relay has stored.
    """
    # ponytail: polls. Have the Rust relay tell this one (LISTEN/NOTIFY) if half a minute between
    # an ask and its search hit is ever too long.
    while True:
        try:
            await store.questions.backfill_embeddings()
        except Exception:
            log.exception("embedding backfill failed")
        await asyncio.sleep(max(0.1, config.EMBED_EVERY_S))  # a 0 in .env must not become a busy loop


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    """Open the storage and start the background work, then close both when the relay stops.

    The first half of this runs before uvicorn opens the port, the second half when the relay is told to stop. The order
    matters: `config.check` ends a start that cannot work, `store.start` applies the migrations, opens the connections
    and looks after the photo bucket, and only then may `embed_missing` use the database. The warm-up of the model
    connection is a task of its own, so a slow provider does not delay the start. On a new database the Rust relay can
    only start after this, because it looks for the migrations that are applied here. At the end the embedding task is
    cancelled before `store.stop` closes the connections it uses. The tests that run in one process go through both
    halves once, by way of `TestClient` in `tests/conftest.py`.

    Args:
        _ (FastAPI): The application, not used.

    Yields:
        None: Once, for as long as requests are served.

    Raises:
        SystemExit: The configuration cannot work (config.check).
    """
    config.check()
    await store.start()
    embedding = spawn(embed_missing())
    spawn(llm.warm(startup=True))
    log.info(
        "relay %r ready: provider=%s profiles=%s",
        config.RELAY_NAME,
        config.PROVIDER,
        {d: str(p) for d, p in config.PROFILES.items()},
    )
    yield
    embedding.cancel()
    await store.stop()


app = FastAPI(title="AskRelay relay", lifespan=lifespan)
app.add_middleware(Arrival)
# asks first: routers are tried in this order, and only the ask has a deadline. No path is in two of them.
for subject in (asks, accounts, system, sessions, questions, practice):
    app.include_router(subject.router)


@app.get("/", include_in_schema=False)
async def index() -> FileResponse:
    """Serve the web page: sign-in, account, practice.

    Browsers ask for this at port 8000. The Rust relay has no such route, so its `proxy` passes the request on to here.
    The app opens the same page in the system's sign-in sheet when somebody signs in with a passkey, or with Google,
    Apple or an email that a mail confirms (`PageSignIn`). No token is needed yet: the page's own script signs the
    person in, and then calls the other routes with the token it got. The file is read again for each request, so a
    changed `index.html` shows at the next reload, without a restart.

    Returns:
        FileResponse: The page, which no site may frame.
    """
    return FileResponse(WEB, media_type="text/html", headers=PAGE_HEADERS)
