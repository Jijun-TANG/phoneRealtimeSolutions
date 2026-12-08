# AskRelay

Point an iPhone at a quiz question, tap once, and get the answer inside 5, 10, 30 or 60 seconds.
A relay (this Mac, or an iPad) asks the vision model. Every question is kept, and a practice page
lets you train on them: 4-choice QCM or a blank to fill, in French or English.

```
iPhone (camera, one tap) ──photo──▶ relay ──▶ Claude / OpenAI / OpenRouter / Grok / local agent
        ▲                             │
        └── answer first, then the review (question text, explanation, key errors)
```

* Design, API contract, data model and what is verified: [docs/BUILD_PLAN.md](docs/BUILD_PLAN.md)
* Working rules for this code base: [CLAUDE.md](CLAUDE.md)
* `iphone-screen-llm-kit/` is the earlier screen-streaming prototype, kept as a reference.

## Status

Built and tested with a **fake model**, and against a local stand-in for the Claude API. Not yet
done: a run against a real model, and a run on a physical iPhone or iPad. See BUILD_PLAN §11.

## 1. Run the Mac relay

```bash
docker compose up -d            # Postgres + pgvector, and a local S3 store for the photos
```

The Mac relay is two programs. Start them in this order, each in its own terminal:

```bash
cd relay && uv sync && uv run uvicorn app.main:app --host 127.0.0.1 --port 8001
```

```bash
cd relay-rs && cargo build --release && HOST=0.0.0.0 caffeinate -i ./target/release/relay-rs
```

uv builds `relay/.venv` on Python 3.12 (`relay/.python-version`). To choose which Python 3.12, name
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

## 2. Add a user and pair a phone

```bash
cd relay && uv run python -m app.pair --name alice
```

It prints a QR code (scan it with the iPhone Camera app, then open it in AskRelay) and the link
to the practice page. Both carry the user's token: the practice page asks for it when it is opened
without that link. Run it again with another name for a second person. `--revoke alice`
invalidates Alice's token on every device.

## 3. Build the app

Open `ios/AskRelay.xcodeproj` in Xcode, choose your team under Signing & Capabilities, and run it
on an iPhone. The app keeps a list of relays: pick the Mac or an iPad in Settings. The first run on
a real iPhone, step by step, is in section 8 of the instruction page linked under Tests.

To use an **iPad as the relay**, install the same app on it and choose "Use this device as a
relay". Enter the model provider and key there, then scan the QR code it shows with the phone.
The iPad relay answers questions and keeps a local history. Search and the practice page need the
Mac relay.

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
cd relay && uv run pytest -q
```

Build `relay-rs` first: the Python test suite starts both relays and holds them to the same contract.

Every step with the output to expect, from a fresh checkout to the load generator, is in
[docs/2026-12-07/run_time_testing_instructions.html](docs/2026-12-07/run_time_testing_instructions.html).

```bash
cd ios && xcodebuild test -project AskRelay.xcodeproj -scheme AskRelay -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build
```

## Privacy

Photos go to the model provider you configure. They are stored in the local S3 store and deleted
after `RETENTION_DAYS` (`uv run python -m app.purge`). Use plain HTTP only on a Wi-Fi you trust:
on shared networks use Tailscale (BUILD_PLAN §8).
