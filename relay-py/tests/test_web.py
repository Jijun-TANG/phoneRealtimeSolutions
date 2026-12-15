"""The web page in a real browser: tests/web_flow.js drives Chromium (Node + Playwright, with a
virtual passkey authenticator) through sign-up, sign-in, passkeys, Connect an iPhone, the app's
sign-in page, sign out everywhere, the practice link, practice while the relay fails, and French. Once
against a Python relay, once against the Rust relay in front of one (fake model, test database, a free
port on localhost). tests/web_signin.js does the same for signing in with Google or a confirmed email,
with a stand-in for the Supabase project.

Skipped when Node or Playwright is missing: `node -e "require('playwright')"` must work.
Set ASKRELAY_WEB_SHOTS to a folder to keep screenshots of the page (light, dark, phone, French).
"""

import json
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

import pytest

from accounts.helpers import SECRETS
from accounts.supabase_project import SupabaseProject
from harness import RELAY_DIR, RUST_RELAY, ask, db, events, new_session, start_pair, start_relay, stop_relay, token

INVITE = re.compile(r"Invite code: ([0-9A-Z]{5}-[0-9A-Z]{5})\n")


def _playwright() -> bool:
    """Is there a Node that can load Playwright?

    It runs once, while the file is being loaded, because `pytestmark` needs the answer before any test starts.
    Playwright is the library with which `web_flow.js` steers Chromium. Only the tests of the page need it, so the rest
    of the suite also runs on a computer without Node.

    Returns:
        bool: False skips the tests of this file.
    """
    node = shutil.which("node")
    return (
        bool(node)
        and subprocess.run([node, "-e", "require('playwright')"], capture_output=True, timeout=60).returncode == 0
    )


pytestmark = pytest.mark.skipif(
    not _playwright(), reason="Node with Playwright is not installed: node -e \"require('playwright')\""
)


def _cli(*args: str) -> str:
    """The command line as the Mac's owner runs it.

    The test calls this for the invite that `web_flow.js` then uses on the page. The command is a process of its own
    beside the relay. It finds the same test database, because `harness.py` has put the address into the environment
    that it inherits. A command that fails stops the test here, with what it printed.

    Args:
        *args (str): The module, then its arguments.

    Returns:
        str: What it printed.
    """
    done = subprocess.run([sys.executable, "-m", *args], cwd=RELAY_DIR, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, done.stderr
    return done.stdout


def _browse(script: str, flow: dict) -> dict:
    """Run a flow in Chromium, and fail with the step it stopped at.

    The browser tests run their flows through this: `web_flow.js` for the page and its accounts, `web_signin.js` for
    signing in through a project. Node runs the flow as a process of its own while the test waits, up to five minutes,
    and the relays and the stand-in serve it from their own processes and threads. The flow's last line is JSON: how far
    it got, and every secret it used, which the test then looks for in the logs with `_leaks`.

    Args:
        script (str): The flow, a file of this folder.
        flow (dict): What it needs to know, as JSON in its environment.

    Returns:
        dict: `steps`, the names of what was done, and `secrets`, what must be in no log.
    """
    ran = subprocess.run(
        ["node", str(Path(__file__).with_name(script))],
        env={**os.environ, "ASKRELAY_WEB_FLOW": json.dumps(flow)},
        capture_output=True,
        text=True,
        timeout=300,
    )
    lines = ran.stdout.strip().splitlines()
    result = json.loads(lines[-1]) if lines else {"ok": False, "error": ran.stderr[-3000:]}
    assert result["ok"], f"failed at: {result.get('failed_at')}\n{result.get('error')}\n{ran.stderr[-2000:]}"
    return result


def _leaks(relays: list, secrets: list[str]) -> list[str]:
    """Look for secrets in what relays have written.

    The browser tests call it last, with the secrets that the flow reported;
    `test_anyone_signs_in_through_supabase_in_a_browser` adds those of the account helpers (`SECRETS`). `start_relay`
    has sent the output of each relay to a file, and the one behind a Rust relay has a file of its own. Any
    `@example.org` counts as a leak, since every address of the flows ends with it.

    Args:
        relays (list[Relay]): The relays, each with the one behind it.
        secrets (list[str]): Passwords, codes and tokens. An empty one is left out.

    Returns:
        list[str]: Those that are in a log, and `@example.org` when an email is.
    """
    logs = [one.log.read_text() for relay in relays for one in (relay, relay.behind) if one]
    return [value for value in (*secrets, "@example.org") if value and any(value in log for log in logs)]


@pytest.mark.parametrize("front", ["python", "rust"])
def test_the_page_in_a_browser(front):
    """Every step of web_flow.js, then a look at the logs: nothing secret that was typed or handed out is in them.

    First the relay starts, alone or as a pair, with the public address of a Mac at home. Then the test prepares what
    somebody has before opening the page: an invite from `_cli`, and a user made by `token` with one answered question
    to practise. `web_flow.js` gets all this as JSON in an environment variable. It runs in Node, as a process of its
    own, and steers Chromium, which talks to the relay as a person's browser would, while the test waits for it to end.
    Its last line says how far it came and lists every password, code and token it has used. With that list the test
    searches the logs of the relays. The run with Rust in front shows that the page and its sign-in also work through
    `proxy`.

    Args:
        front (str): Who the browser talks to. 'rust' is the relay as it runs in service: the Rust front door on
            the page's port, passing every account route (and the page) to the Python relay.
    """
    if front == "rust" and not RUST_RELAY.exists():
        pytest.skip("relay-rs is not built: cd relay-rs && cargo build --release")
    # PUBLIC_URL as on a Mac at home: the address the phone is sent to. The browser is at localhost.
    public = {"PUBLIC_URL": "http://my-mac.local:8000"}
    relay = start_relay("python", public) if front == "python" else start_pair(python_extra=public)
    try:
        base = relay.base.replace("127.0.0.1", "localhost")
        printed = _cli("app.account", "invite")
        invite = INVITE.search(printed)[1]
        # the link for the page, next to the one for the phone
        assert f"http://localhost:8000/#invite={invite}" in printed
        # A user made by app.pair, with one answered question to practise on.
        pair_name = "web-pair-" + uuid.uuid4().hex[:8]
        headers = token(pair_name)
        done = events(ask(relay, headers, new_session(relay, headers)))[-1][1]
        assert done["status"] == "answered"
        ((question,),) = db(
            "select question_text from questions where ask_id = %s order by idx limit 1", (done["ask_id"],)
        )
        shots = os.environ.get("ASKRELAY_WEB_SHOTS", "") if front == "python" else ""
        flow = {
            "base": base,
            "invite": invite,
            "badInvite": "AAAAA-AAAAA",
            "pairToken": headers["Authorization"].split()[1],
            "pairName": pair_name,
            "question": question,
            "python": sys.executable,
            "relayDir": str(RELAY_DIR),
            "shots": shots,
        }
        result = _browse("web_flow.js", flow)
        assert len(result["steps"]) >= 20

        # What the relays wrote while a person used the page: no password, code, token or email.
        python_log = (relay.behind or relay).log.read_text()
        assert "POST /v1/auth/passkey/login" in python_log and "auth route=add_passkey status=201" in python_log
        assert _leaks([relay], result["secrets"]) == [] and len(result["secrets"]) >= 10
    finally:
        stop_relay(relay)


def test_anyone_signs_in_through_supabase_in_a_browser():
    """Every step of web_signin.js: three relays on one database, the first one behind the Rust relay when it is built.

    Three relays share the test database: the first lets anyone in, behind the Rust relay when that is built; the second
    asks for invite codes; the third has no project. The test starts a `SupabaseProject` of its own and prints three
    invites with `_cli`, one for each use in the flow. `web_signin.js` then drives Chromium through Google, an account
    made by the link of a mail, a stranger who registered the address first, a new password, the app's sign-in sheet, an
    older account and a project that does not answer, while the test waits. At the end the log of the first relay must
    show a sign-in through `supabase` and an `email_in_use`, and no log may hold a secret.
    """
    project = SupabaseProject()
    public = {"PUBLIC_URL": "http://my-mac.local:8000"}
    supabase = {**public, "SUPABASE_AUTH_URL": project.url, "SUPABASE_KEY": project.KEY}
    anyone = {**supabase, "SIGN_UP": "open"}
    relays = [start_pair(python_extra=anyone) if RUST_RELAY.exists() else start_relay("python", anyone)]
    try:
        relays.append(start_relay("python", supabase))  # SIGN_UP=invite, as in every other test
        relays.append(start_relay("python", {**public, "SIGN_UP": "open"}))
        base, invited, plain = (relay.base.replace("127.0.0.1", "localhost") for relay in relays)
        flow = {
            "base": base,
            "invited": invited,
            "plain": plain,
            "project": project.url.removesuffix("/auth/v1"),
            "invites": [INVITE.search(_cli("app.account", "invite"))[1] for _ in range(3)],
            "shots": os.environ.get("ASKRELAY_WEB_SHOTS", ""),
        }
        result = _browse("web_signin.js", flow)
        assert len(result["steps"]) >= 15
        log = (relays[0].behind or relays[0]).log.read_text()
        assert "auth route=supabase status=200" in log and "status=409 user=- code=email_in_use" in log
        assert _leaks(relays, [*result["secrets"], *SECRETS]) == [] and len(result["secrets"]) >= 8
    finally:
        for relay in relays:
            stop_relay(relay)
        project.httpd.shutdown()
