# CLAUDE.md

AskRelay: point an iPhone at a quiz question (paper or another screen), tap once, and get the
answer inside a deadline of 5, 10, 30 or 60 seconds. A relay calls the vision LLM: the Mac relay
(a Rust front door for the ask path, a FastAPI relay behind it for everything else, PostgreSQL +
pgvector, local S3) or an iPad running the same app in Relay mode. Past questions feed a practice
web page (QCM or fill-in-the-blank, French or English).

**The source of truth is [docs/BUILD_PLAN.md](docs/BUILD_PLAN.md):** architecture, API contract
(§6), data (§5), status of what is verified (§11). If code and plan disagree, fix one of them in
the same change. Never let them drift apart. Why the ask path is in Rust (`relay-rs/`), what was
measured and what is not verified is in [docs/BUILD_PLAN_RUST.md](docs/BUILD_PLAN_RUST.md).

## Layout

```
shared/              system_prompt.txt + answer_schema.json: read by BOTH relays. scanner_cases.json: test vectors
relay/               Python 3.12+ FastAPI relay (Mac), behind the Rust relay on 127.0.0.1:8001:
                     practice, search, history, web page, embeddings. Every ask too with ASKS_VIA=python.
  app/config.py      environment → constants, deadline profiles, token signing
  app/main.py        routes, auth, the ask stream (SSE), practice grading
  app/accounts.py    the 19 account and sign-in routes (BUILD_PLAN §6.5)
  app/signin.py      pure: passwords (scrypt), codes, PKCE, Apple and Google ID tokens, passkeys
  app/users.py       the token check: one user read, cached, shared by every route
  app/account.py     command line: invite | reset | list | disable | enable
  app/llm.py         answers-first scanner, backends: anthropic | OpenAI-compatible | fake
  app/store.py       all SQL, S3 photos, embeddings
  app/pair.py        creates a user, prints the pairing QR      app/purge.py  retention
  app/web/index.html the relay's page: sign in, account, Connect an iPhone, practice (one file, no build step)
  migrations/        numbered .sql files, applied at startup
  tests/test_api.py      in-process tests (fake model)
  tests/test_accounts.py every account route, the token rules, the command line, the logs
  tests/test_web.py      the page in Chromium (web_flow.js). Skipped without Node and Playwright.
  tests/test_contract.py black-box contract tests: the SAME tests against Python, Rust, and Rust as a proxy
  tests/test_relay_rs.py process-level tests of the Rust relay (lock, kill -9, startup load, the two relays as one)
  tests/test_claude.py   both relays against a stand-in for the Messages API (no real call)
relay-rs/            Rust relay (Mac), the front door on port 8000: answers the ask path (fake,
                     anthropic) and passes everything else to the Python relay
  src/main.rs        router, sessions, single-writer lock, startup load, proxy to the Python relay
  src/ask.rs         the ask route, flights, the ask itself
  src/store.rs       all SQL of the Rust relay     src/s3.rs  photo upload, signed by hand
  src/auth.rs        signed tokens                 src/config.rs  environment, deadline profiles
  src/llm.rs         answers-first scanner, Claude over the Messages API (reqwest, no SDK), the fake model
  src/timing.rs      stopwatch with named stages: where the time of an ask went (`stages=` in its log line)
  src/bin/burst.rs   load generator: burst | retry | dbhop (fake model, test database). Reads the stages.
ios/AskRelay/        SwiftUI app, iOS 18+, Swift 6: Scanner role
  Core/              Foundation only: AppModel (+SignIn, +Links, +Asks, +History, +Account), RelayClient,
                     Wire + AccountWire (the DTOs of §6), CaptureFlow, Notice, RelayAddress, Transport
  Platform/          behind Core's seams: LiveEnvironment (URLSession), Keychain, Camera, Speaker
  Views/             SwiftUI screens: Welcome, SignIn, MainTabs (Answer, History, Settings), Account, …
  Relay/             Relay mode: HTTPServer, LLMClient, RelayCore, RelayModeView
ios/AskRelayTests/   Swift Testing. Core/ runs with `swift test`, on Linux too. CameraTests, RelayModeTests: Xcode only.
ios/Package.swift    builds Core and its tests without Xcode
ios/Tools/uicheck/   type-checks every app file on Linux against stand-ins for Apple's frameworks
ios/Tools/live-test.sh  the app's Core against both relays, running (database askrelay_live)
.github/workflows/ios.yml  Xcode build and tests on GitHub's Macs. Started by hand only. Never run.
docs/2026-12-10/connect_and_sign_in.html  the user's guide: accounts, passkeys, https, Xcode, the app
docs/2026-12-13/how_it_works.html  for developers: modules, flows, why it is fast, and a reader for the relay's log
docker-compose.yml   Postgres 17 + pgvector (5432), RustFS S3 (9000), both on 127.0.0.1
iphone-screen-llm-kit/  OLD prototype: reference only, do not edit
```

## Commands

```bash
docker compose up -d                                             # Postgres + S3
cd relay && uv sync
uv run uvicorn app.main:app --host 127.0.0.1 --port 8001         # Python relay, behind. Start it first: it applies migrations.
uv run pytest -q                                                 # fake model, db askrelay_test, bucket askrelay-test
uv run python -m app.account invite                              # a code to create an account (24 h, once)
uv run python -m app.account reset alice@example.com             # a code for a new password (1 h, once)
uv run python -m app.account list                                # also: disable | enable <email or name>
uv run python -m app.pair --name alice                           # user without an account + pairing QR + practice link
ASKRELAY_WEB_SHOTS=/tmp/shots uv run pytest -q tests/test_web.py # the page in a browser, with screenshots
uv run python -m app.purge [--session <uuid>]                    # retention

cd relay-rs
cargo build --release && cargo test --release && cargo clippy --release --all-targets -- -D warnings
HOST=0.0.0.0 caffeinate -i ./target/release/relay-rs             # Rust relay, the front door on port 8000
caffeinate -is ./target/release/burst burst --relay rust --phones 30 --runs 3   # request in -> model call, p50 / p95 / p99
caffeinate -is ./target/release/burst retry --relay rust --taps 1000            # same key again while the ask runs
./target/release/burst dbhop                                     # the database round trip on its own

cd ios
swift test                                                       # Core, no simulator. Swift 6.2 tools (Xcode 26).
docker run --rm -v "$PWD:/work:ro" -v askrelay-build:/build -w /work swift:6.2 swift test --scratch-path /build -Xswiftc -warnings-as-errors   # the same without a Mac
sh Tools/uicheck/check.sh                                        # every app file type-checked on Linux (Docker)
Tools/live-test.sh                                               # Core against both relays (Docker, cargo, uv)
xcodebuild -project AskRelay.xcodeproj -scheme AskRelay -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build build
xcodebuild test -project AskRelay.xcodeproj -scheme AskRelay -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build
```

Simulator: no camera, so the photo button uses a built-in demo question. To pair it, run
`uv run python -m app.pair --name me --url http://localhost:8000` and then the
`xcrun simctl openurl booted '…'` line it prints. An app in Relay mode writes its own pairing link
to `Documents/pairing-link.txt` in simulator builds.

`.env` at the repository root configures both relays. The one created by the build uses
`LLM_PROVIDER=fake`: real answers need `anthropic` (or another provider) and a key.
`ASKS_VIA=python` is the way back: the Rust relay then passes every request to the Python relay.
`.claude/launch.json` starts the two as `relay` (port 8000) and `relay-python` (port 8001).

## Invariants (do not break)

- **Nothing before the model call except one local DB round trip** in the Python relay, and none
  at all in the Rust relay. The `asks` insert runs beside the call. The photo upload starts once
  the answer is out: beside the call, it slows every other ask of a burst. `pre_model_us` (request
  headers in → model call) and `overhead_ms` (handler → model call) are stored per ask: a change
  that raises them is a bug. Measure with `burst`, three runs, cold (1 s idle between rounds), and
  with the Mac held awake (`caffeinate -is`).
- **Answers first.** The schema and prompt put `answers` before `reviews`. The `answer` event
  goes out the moment the scanner sees the array close. Don't reorder, don't add fields before it.
- **One contract, three implementations.** `relay/app/main.py`, `relay-rs/src/ask.rs` and
  `ios/AskRelay/Relay/RelayCore.swift` implement BUILD_PLAN §6. The Swift DTOs in `Core/Wire.swift`
  and `Core/AccountWire.swift` mirror it field for field (snake_case on the wire). Change all of
  them, the DTOs and the plan together. `relay/tests/test_contract.py` runs the same tests against the Python relay, the Rust
  relay, and the Rust relay as a proxy in front of Python: it must stay green on all three.
- **The Rust relay is the single writer of asks.** At startup it takes a Postgres advisory lock
  (a second relay on the same database exits), loads every Idempotency-Key and session, then
  answers the idempotency check from memory. Never weaken the lock, and never write `asks` rows
  behind its back while it runs: asks enter through port 8000 only, never straight into the
  Python relay on 8001. Who answers asks (`ASKS_VIA`, the provider) is fixed at startup.
- **The Python relay is not optional.** It applies the migrations, serves every route the Rust
  relay does not answer, and embeds the questions the Rust relay stored (every `EMBED_EVERY_S`).
  Without it the ask path still answers and the rest returns 502.
- **`shared/` is the only copy of the prompt and schema.** Never paste them into Python, Rust or
  Swift. The schema goes out in the order it is written, `answers` first: `relay-rs` builds JSON
  with `serde_json`'s `preserve_order`. Don't turn it off.
- **Idempotency:** every ask carries `Idempotency-Key`. A retry joins the running ask or replays
  the stored one. Never a second model call. Tests cover this on both sides: keep them green.
- **PostgreSQL + pgvector for structured data, S3 API for photos.** No ORM, no second database.
  The relay talks to S3 only through `S3_ENDPOINT`, so the server behind it can change.
- **Only required data:** no raw provider replies, no thinking text. An `llm_calls` row keeps the
  reply only when it could not be parsed.
- **Migrations:** never edit an applied `migrations/*.sql`. Add `00N_description.sql`. The Python
  relay applies them at startup; the Rust relay only checks, and refuses to start without them.
- **Auth fails closed.** Signed per-user tokens (`config.make_token`). The relay refuses to start
  without `RELAY_SECRET` (32+ characters). LLM keys live only in `.env` (Mac) or the Keychain
  (iPad relay). A phone holds only relay tokens, in the Keychain.
- **One uvicorn worker.** In-flight asks live in memory (see the `ponytail:` note in `main.py`).
- **Every model attempt writes an `llm_calls` row**, including errors, timeouts and refusals.
- **Never log** images, question text, answers or tokens. Log ids, model, status, timings.

## Claude API rules (`relay/app/llm.py`, `relay-rs/src/llm.rs`, `ios/AskRelay/Relay/LLMClient.swift`)

- Deadline profiles are `model@effort[+fast]`. Defaults: 5 s `claude-haiku-5-5@off`, 10 s
  `claude-opus-5-5@low`, 30 s `@medium`, 60 s `@high`. Which model answers a tier is the user's
  decision: change `PROFILE_*`, don't hard-code. Exact IDs, never with date suffixes.
- Python uses the official `anthropic` SDK (`AsyncAnthropic`, `client.beta.messages.stream`).
  The `openai` SDK is only for non-Claude providers. Swift and Rust have no official SDK: the iPad
  relay calls the Messages API over `URLSession`, `relay-rs` over `reqwest`. The Rust request must
  stay equal to the SDK's, body for body and `anthropic-version` included: `test_claude.py`
  compares them. Change `anthropic_request` and `claude_body` together.
- Always send `output_config.effort`. Structured output is `output_config.format` (JSON schema).
- Never send `temperature`/`top_p`/`top_k`, `budget_tokens`, or an assistant prefill: 400 on
  current models. `thinking: {"type": "disabled"}` only for `@off` profiles (Haiku 5.5 accepts it,
  Opus 5.5 rejects it: lower the effort instead).
- Refusal fallbacks (`betas=["server-side-fallback-2026-07-01"]`, `fallbacks="default"`) only on
  models that have them (`supports_fallbacks`). Never on Haiku 5.5.
- Check `stop_reason` before reading content: `refusal` → ask `refused`, `max_tokens` → `failed`.
  Store `message.model`, which changes after a fallback.
- One single-turn request per ask, no earlier Q&A as context, no thinking blocks replayed.
- Typed SDK errors (`RateLimitError`, `APIStatusError`, `APITimeoutError`, `APIConnectionError`),
  never string matching. Without an SDK: by HTTP status and `error.type`.

## Conventions

**Algorithms:** The easiest ways to realize the desired functionalities are preferred (Keep it simple and clear). Extensibilities should also be concerned while several simple solutions are available, and ask questions to user/developer when you are not sure. SOLID principles should also be applied while crafting new functions and modules.

```SOLID
• Single Responsibility Principle: A class or module should have one clear job—and therefore only one main reason to change.
• Open/Closed Principle: Code should be easy to extend with new behavior without rewriting existing, working code.
• Liskov Substitution Principle: Subtypes should be usable wherever their parent type is expected without breaking expected behavior.
• Interface Segregation Principle: Keep interfaces small and specific so callers aren't forced to depend on methods they don't use.
• Dependency Inversion Principle: High-level logic and low-level details should both depend on abstractions (like interfaces), rather than high-level code depending directly on concrete implementations.
```

**Python:** raw SQL with psycopg 3 async, every query in `store.py`. Async all the way: blocking
work (boto3, fastembed) goes through `asyncio.to_thread`. Request builders (`anthropic_request`,
`openai_request`) stay pure so tests can check their shape. Use google style comments on every functions you created. 

**Swift:** Swift 6 strict concurrency, zero warnings. One `@MainActor @Observable` `AppModel`.
Core imports Foundation only and holds every request, rule and sentence shown to the user, each with a test that runs under `swift test`.
Platform and Views hold what needs an Apple framework and stay thin: a view reads the model and calls it, nothing more.
async/await `URLSession`, Network.framework for the embedded server. No third-party packages.
Pure logic (SSE reader, multipart, HTTP parser, scanner, request bodies) stays free of UI so the
test target can cover it. The Xcode project uses synchronized folders: new files in
`ios/AskRelay/` join the target without editing `project.pbxproj`.

**Rust:** edition 2021, `cargo clippy -- -D warnings` clean. No `unwrap()` on a request path. Every
SQL statement in `relay-rs/src/store.rs`. Request builders stay pure, and the Claude stream is
read by a state machine fed one event at a time, so tests replay whole streams. No new crate when
one in `Cargo.toml` does the job: the photo upload is signed by hand, there is no AWS SDK.

**Simplicity:** the shortest change that is correct. No abstraction with a single implementation.
Mark deliberate shortcuts with a `ponytail:` comment naming the limit and the upgrade path.

## Testing

- Relay changes: `uv run pytest -q` must pass. A new branch in the ask path needs a test, and a
  contract-visible one needs it in `test_contract.py`, which starts both relays: build `relay-rs`
  first, or its Rust runs are skipped.
- A change to the Claude request or to how a reply is read needs its case in `test_claude.py`:
  both relays against a local stand-in for the Messages API. Free, and never the real API.
- Rust relay changes: `cargo test --release`, clippy, and the whole pytest suite.
- A new test of timing or ordering: break the code once and watch it fail before trusting it.
- iOS changes: `swift test` must pass (in `ios/`, or the `swift:6.2` Docker line on Linux), and
  `sh ios/Tools/uicheck/check.sh` for a change to a screen. On a Mac, `xcodebuild test …` too:
  uicheck does not prove that Xcode builds the app. A contract change needs a test in
  `ContractTests`. A Relay mode change needs one in `RelayModeTests` (Xcode only).
- Anything that calls a real model costs money: run it only when asked (curl in BUILD_PLAN §6.4).
- Say plainly what was not verified. As of 2026-12-10: no real model has ever been called (Python,
  Swift or Rust), and nothing has run on a physical device (camera, speech, Wi-Fi, a real iPad
  relay). The two Mac relays have only answered the fake model and a stand-in for the Claude API.
  As of 2026-12-13 the app builds with Xcode 27.2 and its Answer tab was driven in the simulator, upright
  and on its side; the simulator has no camera, so the live picture on its side is not verified. No real passkey, Safari, https
  address, Apple or Google sign-in has been tried (BUILD_PLAN §11).

## Gotchas

- `URLSession.AsyncBytes.lines` drops empty lines: the SSE reader dispatches on `data:` lines.
- Plain HTTP to the LAN needs `NSAllowsLocalNetworking` + `NSLocalNetworkUsageDescription`. The
  first request shows iOS's local-network prompt. If declined, every request fails until it is
  re-enabled in Settings › Privacy › Local Network.
- School, office and hotel Wi-Fi often isolate clients. Use Tailscale (`tailscale serve --bg 8000`),
  set `PUBLIC_URL` to the HTTPS URL, pair again.
- Turning an iPhone from one landscape straight to the other changes no size: no layout pass follows.
  What must follow the screen watches the scene's `effectiveGeometry` (`CameraPreview`).
- The iPad relay only runs while its app is on screen: iPadOS suspends it in the background.
- The Mac sleeping kills a session: run the relay under `caffeinate -i`. It also ruins a
  measurement without any error: a `burst` run that slept showed a 65 ms p95 and took 17 minutes.
- The Rust relay refuses to start before the Python relay has applied the migrations, and while
  another Rust relay holds the same database. Start Python first.
- MinIO no longer publishes images: the compose file uses RustFS, tag `latest` (pin it).
- `questions.embedding` is `vector(384)`. Another 384-d `EMBED_MODEL` needs only
  `UPDATE questions SET embedding = NULL`. Another dimension needs a migration.
- A device build needs a development team: set it in Xcode › Signing & Capabilities.
- `relay/.python-version` pins Python 3.12. On 3.15 `uv sync` and `uv run` fail: `onnxruntime` (under
  `fastembed`) has no wheel for it. No virtual environment to create or activate: `uv run` owns `relay/.venv`.
  uv takes the first 3.12 it finds, which can be Homebrew's: `uv sync --python <path>`, once, builds
  `relay/.venv` from a chosen interpreter, and uv keeps it.
