"""Create (or re-show) a user and print the pairing QR code.

uv run python -m app.pair --name alice          QR code, deep link and practice page URL
uv run python -m app.pair --name alice --print-token
uv run python -m app.pair --revoke alice        invalidate alice's token on every device
"""

from __future__ import annotations

import argparse
import asyncio
from urllib.parse import quote, urlencode

import qrcode

from . import config, store


async def main() -> None:
    """Create or find a user and print its token as a QR code, a link and a page address, or revoke its tokens.

    Pairing the name of a disabled user enables it again (store.accounts.upsert_user).

    `asyncio.run` starts this when somebody types `python -m app.pair` on the Mac, in a process of its own beside a
    relay that may be running. `store.start` comes before any user is looked up and also applies missing migrations, so
    pairing works even when the relay has never run. `upsert_user` then gives the user, and `make_token` signs the
    token: the app reads it from the link behind the QR code, the practice page from the end of its address. A running
    relay is not told. It accepts a new token at once, because a token that its remembered row refuses makes it read the
    row again; after `--revoke` the old tokens can still work there for up to 30 seconds.

    Raises:
        SystemExit: The configuration cannot work (config.check).
    """
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", default="me", help="user name (created if new)")
    parser.add_argument("--url", default=config.PUBLIC_URL, help="relay URL the phone should use")
    parser.add_argument("--print-token", action="store_true", help="print only the token")
    parser.add_argument("--revoke", metavar="NAME", help="invalidate this user's token")
    args = parser.parse_args()
    config.check()
    await store.start()
    try:
        if args.revoke:
            row = await store.accounts.revoke_user(args.revoke)
            print(f"revoked: {args.revoke}. Pair again to get a new token." if row else f"no user named {args.revoke}")
            return
        user = await store.accounts.upsert_user(args.name)
        token = config.make_token(user["id"], user["token_version"])
        if args.print_token:
            print(token)
            return
        url = args.url.rstrip("/")
        link = "askrelay://pair?" + urlencode(
            {"url": url, "token": token, "name": config.RELAY_NAME, "kind": "mac"}, quote_via=quote
        )
        code = qrcode.QRCode(border=2)
        code.add_data(link)
        code.print_ascii(invert=True)
        print(f"User: {user['name']}   Relay: {config.RELAY_NAME} ({url})")
        print("Scan the QR code with the iPhone Camera app, then open it in AskRelay.")
        print(f"\nSimulator:\n  xcrun simctl openurl booted '{link}'")
        print(f"\nPractice page (keep this URL private, it contains the token):\n  {url}/#t={token}")
    finally:
        await store.stop()


if __name__ == "__main__":
    asyncio.run(main())
