"""Accounts, from the Mac's terminal: invite codes, reset codes, who has an account.

  uv run python -m app.account invite [--email E] [--hours 24] [--url URL]
        an invite code (one account, once). No email is ever sent: hand the code over yourself.
  uv run python -m app.account reset <email> [--url URL]
        a reset code (1 hour) for a forgotten password
  uv run python -m app.account list
  uv run python -m app.account disable <email | name>   sign-in refused, every token dead
  uv run python -m app.account enable  <email | name>

Whoever can run this owns the relay: it asks for nothing. Codes are printed here and nowhere
else; the database keeps their hashes.
"""
from __future__ import annotations

import argparse
import asyncio
from urllib.parse import quote, urlencode

import qrcode

from . import config, signin, store

INVITE_HOURS = 24.0
RESET_HOURS = 1.0


def _shown(text: str | None) -> str:
    """A name or an email as this terminal may print it: quoted and escaped, never raw (a user
    chooses its display name, and app.pair takes any name)."""
    return "-" if text is None else repr(text)


def _email(raw: str) -> str:
    email = signin.clean_email(raw)
    if email is None:
        raise SystemExit(f"not an email address: {_shown(raw)}")
    return email


async def _new_code(kind: str, hours: float, email: str | None) -> str:
    code = signin.new_code()
    await store.insert_code(signin.hash_code(signin.normalize_code(code)), kind, hours * 3600, email=email)
    return code


def _for_the_phone(url: str, **fields: str) -> None:
    """The link that fills the code in on the iPhone, as a QR code and as text."""
    link = "askrelay://account?" + urlencode({"url": url.rstrip("/"), **fields}, quote_via=quote)
    code = qrcode.QRCode(border=2)
    code.add_data(link)
    code.print_ascii(invert=True)
    print("On the iPhone: scan the QR code with the Camera app, then open it in AskRelay.")
    print(f"  {link}")


async def invite(args: argparse.Namespace) -> None:
    if not 0 < args.hours <= 24 * 365:
        raise SystemExit("--hours must be more than 0")
    email = _email(args.email) if args.email else None
    code = await _new_code("invite", args.hours, email)
    print(f"Invite code: {code}")
    print(f"Makes one account{f' for {_shown(email)}' if email else ''}, once, within {args.hours:g} hour(s).\n")
    _for_the_phone(args.url, invite=code)
    # ponytail: the port every guide uses. A relay moved to another port: put that port in the link.
    print(f"On this Mac:\n  http://localhost:8000/#invite={code}")


async def reset(args: argparse.Namespace) -> None:
    email = _email(args.email)
    row = await store.account(email=email)
    if row is None:
        raise SystemExit(f"no account with the email {_shown(email)} (see: uv run python -m app.account list)")
    if row["revoked_at"] is not None:
        raise SystemExit(f"{row['name']} is disabled: a reset code would open nothing. Enable it first.")
    code = await _new_code("reset", RESET_HOURS, email)
    print(f"Reset code for {_shown(email)}: {code}")
    print("Works once, within 1 hour: Forgot password? on the sign-in screen (the page or the app).")
    print("The new password signs every device out and removes the account's passkeys.\n")
    _for_the_phone(args.url, reset=code, email=email)


async def list_accounts(_: argparse.Namespace) -> None:
    rows = await store.list_users()
    for row in rows:
        ways = [way for way, has in (("password", row["password_hash"]), ("passkey", row["passkeys"]),
                                     ("apple", "apple" in row["providers"]), ("google", "google" in row["providers"])) if has]
        if row["email"] is None and not ways:
            ways = ["pairing token only"]
        print(f"{_shown(row['name'])}  email={_shown(row['email'])}  name={_shown(row['display_name'])}  "
              f"sign-in={','.join(ways) or '-'}  {'DISABLED' if row['revoked_at'] else 'active'}  "
              f"since {row['created_at']:%Y-%m-%d}")
    print(f"{len(rows)} user(s)")


async def set_disabled(args: argparse.Namespace) -> None:
    disabled = args.command == "disable"
    row = await store.set_disabled(signin.clean_email(args.who), args.who, disabled)
    if row is None:
        raise SystemExit(f"no user with the email or the name {_shown(args.who)} (see: uv run python -m app.account list)")
    who = f"{_shown(row['name'])} ({_shown(row['email'])})"
    if disabled:
        print(f"disabled: {who}. Sign-in is refused now; its tokens stop working within 30 seconds.")
    elif row["email"] is None:
        print(f"enabled: {who}. Its old token stays dead: uv run python -m app.pair --name <its name> prints a new one.")
    else:
        print(f"enabled: {who}. It can sign in again; the tokens it had before stay dead.")


async def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    url = {"default": config.PUBLIC_URL, "help": "relay URL the phone should use"}
    command = commands.add_parser("invite", help="print an invite code")
    command.add_argument("--email", help="the code only works for this email")
    command.add_argument("--hours", type=float, default=INVITE_HOURS, help="how long the code works (default 24)")
    command.add_argument("--url", **url)
    command.set_defaults(run=invite)
    command = commands.add_parser("reset", help="print a reset code for a forgotten password")
    command.add_argument("email")
    command.add_argument("--url", **url)
    command.set_defaults(run=reset)
    commands.add_parser("list", help="every user").set_defaults(run=list_accounts)
    for name in ("disable", "enable"):
        command = commands.add_parser(name, help=f"{name} a user")
        command.add_argument("who", metavar="email-or-name")
        command.set_defaults(run=set_disabled)
    args = parser.parse_args()
    config.check()
    await store.start()
    try:
        await args.run(args)
    finally:
        await store.stop()


if __name__ == "__main__":
    asyncio.run(main())
