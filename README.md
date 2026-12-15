# AskRelay

Point an iPhone at a quiz question, tap once, and get the answer inside 5, 10, 30 or 60 seconds.
A relay (this Mac, or an iPad) asks the vision model. Every question is kept, and a practice page
lets you train on them: 4-choice QCM or a blank to fill, in French or English.

```
iPhone (camera, one tap) ──photo──▶ relay ──▶ Claude / OpenAI / OpenRouter / Grok / local agent
        ▲                             │
        └── answer first, then the review (question text, explanation, key errors)
```

* **Start here if you have the relay running and the old app:**
  [docs/2026-12-10/connect_and_sign_in.html](docs/2026-12-10/connect_and_sign_in.html).
  Accounts, passkeys, the https address, building the app with Xcode, and what to do when a step
  shows something else.
* Design, API contract, data model and what is verified: [docs/BUILD_PLAN.md](docs/BUILD_PLAN.md)
* Working rules for this code base: [CLAUDE.md](CLAUDE.md)
* `iphone-screen-llm-kit/` is the earlier screen-streaming prototype, kept as a reference.

## Status

Built and tested with a **fake model**, and against a local stand-in for the Claude API. Not yet
done: a run against a real model, and a run on a physical iPhone or iPad. See BUILD_PLAN §11.

**What changed on 2026-12-10.**

* **The relay has accounts.** You sign in with an email and a password, or with a passkey. The
  page at `http://localhost:8000` opens on a sign-in card. It no longer asks for a token first:
  a token still works, under "Use a token instead". A token is the long line that `app.pair`
  prints. It is not a password and it is not a line of `.env`.
* **Anyone who reaches the relay can make an account** (since 14 December 2026). `SIGN_UP=invite` in
  `.env` asks for a code printed on the Mac instead (`app.account invite`, section 2 below). The relay
  sends no email: a forgotten password is reset with a code too (`app.account reset`).
* **Google, Apple and email with a confirmation mail** come with a Supabase project: two lines in
  `.env`. `docs/2026-12-13/sign_in_and_supabase.html` has the steps.
* **Passkeys work at two addresses only:** `http://localhost:8000` on the Mac itself, and one
  https address that you set in `PUBLIC_URL`. Browsers refuse them anywhere else, and that
  includes `http://<your-mac>.local:8000`.
* **The iPhone app was rebuilt:** a sign-in screen, an Answer tab with a photo button and a send
  button, History, Settings, LLM settings, Account. It turns with the phone. It builds with Xcode
  27.2 and runs in the Simulator (13 December 2026). The guide says how to check the build in one
  command, what to send back if it is red, and how to get the previous app back (commit `5cce7cb`).
* Updating an existing checkout: `git pull`, then start the two programs as below. `uv sync`
  installs one new package and the Python relay adds the account tables at its next start. Old
  tokens and old questions stay.

## 1. Run the Mac relay

```bash
docker compose up -d            # Postgres + pgvector, and a local S3 store for the photos
```

The Mac relay is two programs. Start them in this order, each in its own terminal:

```bash
cd relay-py && uv sync && uv run uvicorn app.main:app --host 127.0.0.1 --port 8001
```

```bash
cd relay-rs && cargo build --release && HOST=0.0.0.0 caffeinate -i ./target/release/relay-rs
```

uv builds `relay-py/.venv` on Python 3.12 (`relay-py/.python-version`). To choose which Python 3.12, name
it once: `uv sync --python /path/to/python3.12`.

The second one is the front door, on port 8000: it answers the phone's questions, and it is
written in Rust so that a whole class tapping at once does not wait (docs/BUILD_PLAN_RUST.md).
The first one stays behind it, reachable from this Mac only: it serves the practice page, search
and history, and it creates the database tables the first time it starts. If the front door ever
misbehaves, `ASKS_VIA=python` in `.env` makes it pass every request to the first program, which
then answers the questions as it did before.

Both read `.env` at the repository root. The `.env` in this folder was created with a
generated `RELAY_SECRET` and `LLM_PROVIDER=fake`, which returns canned answers. For real answers set:

```bash
LLM_PROVIDER=anthropic
ANTHROPIC_API_KEY=sk-ant-...
```

Other providers: `openai`, `openrouter`, `xai` (Grok) with `LLM_API_KEY` and `LLM_MODEL`, or
`agent` for anything that serves an OpenAI-compatible API on a local port. Their questions are
answered by the Python program, through the front door. For Hermes, add
`API_SERVER_ENABLED=true` and `API_SERVER_KEY=...` to `~/.hermes/.env`, restart `hermes gateway`,
and put the same key in `LLM_API_KEY`. All settings are explained in `.env.example`.

## 2. Create an account and connect a phone

Open `http://localhost:8000` on the Mac and choose **Create account**. Then, on the same page:
**Account** to add a passkey, and **Connect an iPhone** for a QR code that signs the phone in
without typing a password.

Anyone who reaches the relay can do the same, and every question they ask is a model call that you
pay. To let in only people you choose, set `SIGN_UP=invite` in `.env`, restart the Python relay,
and give each of them a code (it works once, for 24 hours):

```bash
cd relay-py && uv run python -m app.account invite
```

The other commands: `app.account reset <email>` (a new password), `list`,
`disable <email or name>`, `enable <email or name>`.

A user without an account still works:

```bash
cd relay-py && uv run python -m app.pair --name alice
```

It prints a QR code (scan it with the iPhone Camera app, then open it in AskRelay) and the link
to the practice page. Both carry the user's token. Run it again with another name for a second
person. `--revoke alice` invalidates Alice's token on every device.

## 3. Build the app

Open `ios/AskRelay.xcodeproj` in Xcode, choose your team under Signing & Capabilities, and run it
on an iPhone. A free Apple ID is enough; the app then stops opening after 7 days and must be
installed again. Step by step, with the compile check to run first, in
[section 10 of the guide](docs/2026-12-10/connect_and_sign_in.html#build). The app opens on the
relay's address, then on a sign-in screen. It keeps a list of relays: Settings › Relay.

To use an **iPad as the relay**, install the same app on it and choose "Use this device as a
relay". Enter the model provider and key there, then scan the QR code it shows with the phone.
The iPad relay answers questions and keeps a local history. Search and the practice page need the
Mac relay.

To use the app **without any relay**, switch on Settings › Direct mode › "Ask the model without a relay" (on
a phone that has no relay yet, the same button is on the first screen). Choose the provider and type
your own API key there: it stays in the Keychain of the device. Questions then go straight from the
phone to the model. Nothing is kept afterwards: no history of earlier sessions, no search, no practice page.
Do not share one key with several people this way. Give them a relay.

## 4. Deadlines

The deadline you pick on the phone decides which model and effort answer:

| Deadline | Default |
|---|---|
| 5 s | `claude-haiku-5-5`, thinking off |
| 10 s | `claude-opus-5-5`, effort low |
| 30 s | `claude-opus-5-5`, effort medium |
| 60 s | `claude-opus-5-5`, effort high |

Change them with `PROFILE_5`, `PROFILE_10`, `PROFILE_30`, `PROFILE_60` in `.env`
(`model@effort`, add `+fast` for Claude's fast mode). Whether each default holds its deadline has
not been measured yet.

## 5. Tests

```bash
cd relay-rs && cargo build --release && cargo test --release
```

```bash
cd relay-py && uv run pytest -q
```

Build `relay-rs` first: the Python test suite starts both relays and holds them to the same contract.
Two of its tests drive the page in a browser and are skipped without Node and Playwright.

```bash
cd ios && swift test
```

The logic of the app, with no simulator. It needs the Swift 6.2 tools: Xcode 26 on a Mac, or the
`swift:6.2` Docker image on anything else. On 2026-12-10 it has run on Linux only.
`sh ios/Tools/uicheck/check.sh` type-checks the screens on Linux, and `ios/Tools/live-test.sh` runs
the app's logic against both relays. Neither replaces a build in Xcode.

Every step with the output to expect, from a fresh checkout to the load generator, is in
[docs/2026-12-07/run_time_testing_instructions.html](docs/2026-12-07/run_time_testing_instructions.html).
For accounts, sign-in and the rebuilt app, read
[docs/2026-12-10/connect_and_sign_in.html](docs/2026-12-10/connect_and_sign_in.html) instead of
its sections 5 and 8.

The same build and tests can run on GitHub's Macs: `.github/workflows/ios.yml`, started by hand
only (Actions › iOS build and tests › Run workflow). Nobody has run it.

```bash
cd ios && xcodebuild test -project AskRelay.xcodeproj -scheme AskRelay -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build
```

## Privacy

Photos go to the model provider you configure. They are stored in the local S3 store and deleted
after `RETENTION_DAYS` (`uv run python -m app.purge`). Use plain HTTP only on a Wi-Fi you trust:
a password typed at an `http://` address crosses that network readable. On shared networks use
Tailscale (BUILD_PLAN §8, and section 8 of the guide). Passwords are stored as a salted scrypt
hash, never as text. Deleting an account (page or app, Account) deletes its questions and photos.
