"""The web page in a real browser: tests/web_flow.js drives Chromium (Node + Playwright, with a
virtual passkey authenticator) through sign-up, sign-in, passkeys, Connect an iPhone, the app's
sign-in page, sign out everywhere, the practice link, practice while the relay fails, and French. Once
against a Python relay, once against the Rust relay in front of one (fake model, test database, a free
port on localhost).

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

from harness import RELAY_DIR, RUST_RELAY, ask, db, events, new_session, start_pair, start_relay, stop_relay, token

FLOW = Path(__file__).with_name("web_flow.js")
INVITE = re.compile(r"Invite code: ([0-9A-Z]{5}-[0-9A-Z]{5})\n")


def _playwright() -> bool:
    """Is there a Node that can load Playwright?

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

    Args:
        *args (str): The module, then its arguments.

    Returns:
        str: What it printed.
    """
    done = subprocess.run([sys.executable, "-m", *args], cwd=RELAY_DIR, capture_output=True, text=True, timeout=120)
    assert done.returncode == 0, done.stderr
    return done.stdout


@pytest.mark.parametrize("front", ["python", "rust"])
def test_the_page_in_a_browser(front):
    """Every step of web_flow.js, then a look at the logs: nothing secret that was typed or handed out is in them.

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
        ran = subprocess.run(
            ["node", str(FLOW)],
            env={**os.environ, "ASKRELAY_WEB_FLOW": json.dumps(flow)},
            capture_output=True,
            text=True,
            timeout=300,
        )
        lines = ran.stdout.strip().splitlines()
        result = json.loads(lines[-1]) if lines else {"ok": False, "error": ran.stderr[-3000:]}
        assert result["ok"], f"failed at: {result.get('failed_at')}\n{result.get('error')}\n{ran.stderr[-2000:]}"
        assert len(result["steps"]) >= 20

        # What the relays wrote while a person used the page: no password, code or token.
        python_log = (relay.behind or relay).log.read_text()
        log = python_log + (relay.log.read_text() if relay.behind else "")
        assert "POST /v1/auth/passkey/login" in python_log and "auth route=add_passkey status=201" in python_log
        leaked = [value for value in result["secrets"] if value and value in log]
        assert leaked == [] and len(result["secrets"]) >= 10
        assert "@example.org" not in log
    finally:
        stop_relay(relay)
