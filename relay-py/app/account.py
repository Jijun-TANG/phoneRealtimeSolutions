"""Accounts, from the Mac's terminal: invite codes, reset codes, who has an account.

  uv run python -m app.account invite [--email E] [--hours 24] [--url URL]
        an invite code (one account, once), for a relay with SIGN_UP=invite. No email is ever sent: hand the code
        over yourself.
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
    """Write a name or an email as this terminal may print it: quoted and escaped, never raw.

    A user chooses its display name, and app.pair takes any name.

    Every command of this file passes what it prints about a user through here: `list_accounts` three columns of each
    line, `invite`, `reset` and `set_disabled` the address or the name they speak of, `_email` what was typed when it is
    no address. `repr` turns an escape character or a new line into visible text, so a name cannot move the cursor or
    clear the screen of the person who runs `list`. `test_cli_list_shows_every_user_and_prints_no_name_raw` writes such
    a name with `upsert_user`, as `app.pair` would, and reads the list back.

    Args:
        text (str | None): What the database or the command line holds.

    Returns:
        str: The quoted text, or `-` when there is none.
    """
    return "-" if text is None else repr(text)


def _email(raw: str) -> str:
    """Read an email given on the command line.

    `invite` calls this for `--email`, and `reset` for the address it is given, before either of them stores anything,
    so a typing mistake leaves no code behind. It is the same `clean_email` that the routes use, so the address kept
    with the code in `auth_codes` is spelled exactly as `email_signup` and `email_reset` will compare it later. The
    `SystemExit` passes through the `finally` of `main`, which still closes the connections.

    Args:
        raw (str): As it was typed.

    Returns:
        str: The form the database keeps.

    Raises:
        SystemExit: This is not an email address.
    """
    email = signin.validation.clean_email(raw)
    if email is None:
        raise SystemExit(f"not an email address: {_shown(raw)}")
    return email


async def _new_code(kind: str, hours: float, email: str | None) -> str:
    """Make a one-time code and store its hash.

    `invite` and `reset` call this once their checks have passed. `new_code` draws the code, `hash_code` hashes it in
    the spelling of `normalize_code`, and `insert_code` writes the hash to `auth_codes`: the same two steps that
    `_invite_for` and `email_reset` take with what a person types, so the two hashes meet. A relay that runs meanwhile
    in another process needs no message, because it looks into that table when the code arrives.

    Args:
        kind (str): `invite` or `reset`.
        hours (float): How long the code works.
        email (str | None): The one address it works for. None: any.

    Returns:
        str: The code itself, to print now: nothing can show it again.
    """
    code = signin.codes.new_code()
    await store.codes.insert_code(
        signin.codes.hash_code(signin.codes.normalize_code(code)), kind, hours * 3600, email=email
    )
    return code


def _for_the_phone(url: str, **fields: str) -> None:
    """Print the link that fills the code in on the iPhone, as a QR code and as text.

    `invite` and `reset` end with this, once the code is stored. The phone's Camera app reads the QR code and hands the
    link to AskRelay, where `RelayLink` takes it apart and `AppModel.handle` asks before it contacts a relay it does not
    know; then the sign-in screen opens with the code, and for a reset the email, filled in. The address in the link is
    `PUBLIC_URL` unless `--url` says otherwise, because it must be one that a phone can reach. The link is printed as
    text as well, for whoever cannot scan the screen.

    Args:
        url (str): The relay's address, as the phone must dial it.
        **fields (str): What the link carries besides: `invite`, or `reset` and `email`.
    """
    link = "askrelay://account?" + urlencode({"url": url.rstrip("/"), **fields}, quote_via=quote)
    code = qrcode.QRCode(border=2)
    code.add_data(link)
    code.print_ascii(invert=True)
    print("On the iPhone: scan the QR code with the Camera app, then open it in AskRelay.")
    print(f"  {link}")


async def invite(args: argparse.Namespace) -> None:
    """Print an invite code, for the phone and for the page on this Mac.

    `main` runs this for `app.account invite`, after `config.check` and `store.start`. The sentence that nobody needs a
    code is printed only without a Supabase project: beside one, `email_signup` still asks every new account with a
    password of the relay for a code, even with `SIGN_UP=open`. The code is made in any case. Nothing is used up here:
    `_invite_for` looks at the code when a new account is asked for, and `create_account` consumes it in the transaction
    that writes the account. The address for the Mac's own page ends in `#invite=`, which the page's `boot` reads to
    open Create account with the code filled in.

    Args:
        args (argparse.Namespace): `email` (None: the code works for any address), `hours` and `url`.

    Raises:
        SystemExit: The hours are not above 0 and at most one year (8760), or the email is not an address.
    """
    if not 0 < args.hours <= 24 * 365:
        raise SystemExit("--hours must be more than 0")
    email = _email(args.email) if args.email else None
    if config.SIGN_UP == "open" and not config.SUPABASE_AUTH_URL:
        print("Nobody needs a code on this relay: anyone may make an account (SIGN_UP in .env).")
    code = await _new_code("invite", args.hours, email)
    print(f"Invite code: {code}")
    print(f"Makes one account{f' for {_shown(email)}' if email else ''}, once, within {args.hours:g} hour(s).\n")
    _for_the_phone(args.url, invite=code)
    # ponytail: the port every guide uses. A relay moved to another port: put that port in the link.
    print(f"On this Mac:\n  http://localhost:8000/#invite={code}")


async def reset(args: argparse.Namespace) -> None:
    """Print a reset code for a forgotten password.

    `main` runs this for `app.account reset`. The account is looked up first with `store.accounts.account`, so an
    unknown address or a disabled account gets no code that would open nothing. The person then types the code on the
    app's reset form, where the link fills it in, or on the page's “Forgot password?” card for a password made on the
    relay; `email_reset` consumes it with `reset_password`, sets the new password and ends every earlier token. An
    account that was made through Supabase has no password on the relay, and gets its first one this way.

    Args:
        args (argparse.Namespace): `email` and `url`.

    Raises:
        SystemExit: This is not an email address, no account has it, or the account is disabled.
    """
    email = _email(args.email)
    row = await store.accounts.account(email=email)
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
    """Print every user, oldest first: names, email, ways to sign in, active or disabled, since when.

    `main` runs this for `app.account list`, with one query, `list_users`, that also counts the passkeys of each user.
    Users made by `app.pair` are there too, with neither an email nor a way in but their token. The first column is
    `users.name`, the `acct-` name that both relays write into the log line of each ask, and the name that `disable` and
    `enable` take.

    Args:
        _ (argparse.Namespace): Not used: this command has no option.
    """
    rows = await store.accounts.list_users()
    for row in rows:
        ways = [
            way
            for way, has in (
                ("password", row["password_hash"]),
                ("passkey", row["passkeys"]),
                ("apple", "apple" in row["providers"]),
                ("google", "google" in row["providers"]),
                ("supabase", "supabase" in row["providers"]),
            )
            if has
        ]
        if row["email"] is None and not ways:
            ways = ["pairing token only"]
        print(
            f"{_shown(row['name'])}  email={_shown(row['email'])}  name={_shown(row['display_name'])}  "
            f"sign-in={','.join(ways) or '-'}  {'DISABLED' if row['revoked_at'] else 'active'}  "
            f"since {row['created_at']:%Y-%m-%d}"
        )
    print(f"{len(rows)} user(s)")


async def set_disabled(args: argparse.Namespace) -> None:
    """Disable or enable a user, and say what that does to its tokens.

    `main` runs this for both `disable` and `enable`. One statement in `store.accounts.set_disabled` changes the row;
    disabling also moves the token version, so the old tokens stay dead after an `enable`. A relay that runs meanwhile
    is not told: the Python relay and the Rust relay each keep the row for up to 30 seconds, which is the wait that the
    printed sentence names. After `enable` a sign-in works at once, and so does the token it hands out, because
    `signed_in` drops the row that this relay remembers.

    Args:
        args (argparse.Namespace): `command` (`disable` or `enable`) and `who`, looked for as an email first, then
            as a name.

    Raises:
        SystemExit: No user has this email or this name.
    """
    disabled = args.command == "disable"
    row = await store.accounts.set_disabled(signin.validation.clean_email(args.who), args.who, disabled)
    if row is None:
        raise SystemExit(
            f"no user with the email or the name {_shown(args.who)} (see: uv run python -m app.account list)"
        )
    who = f"{_shown(row['name'])} ({_shown(row['email'])})"
    if disabled:
        print(f"disabled: {who}. Sign-in is refused now; its tokens stop working within 30 seconds.")
    elif row["email"] is None:
        print(
            f"enabled: {who}. Its old token stays dead: uv run python -m app.pair --name <its name> prints a new one."
        )
    else:
        print(f"enabled: {who}. It can sign in again; the tokens it had before stay dead.")


async def main() -> None:
    """Read the command line and run the command it names, with the database open.

    `asyncio.run` starts this when somebody types `python -m app.account` on the Mac, in a process of its own beside a
    relay that may be running. A mistake in the command line ends it in `argparse` before anything is opened. Then
    `config.check` refuses the settings that would stop the relay as well, and `store.start` applies missing migrations
    and opens connections of its own; it also needs the photo store, although no command here touches a photo. The
    command runs next, and `store.stop` closes the connections afterwards, also when the command gave up with a
    `SystemExit`. The relay and this process share nothing but the tables: what the command writes reaches a running
    relay when it next reads them.

    Raises:
        SystemExit: The configuration cannot work (config.check), or the command refuses what it was given.
    """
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
