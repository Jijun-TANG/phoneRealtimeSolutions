# CLAUDE.md

AskRelay: point an iPhone at a quiz question (paper or another screen), tap once, and get the
answer inside a deadline of 5, 10, 30 or 60 seconds. A relay calls the vision LLM: the Mac relay
(a Rust front door for the ask path, a FastAPI relay behind it for everything else, PostgreSQL +
pgvector, local S3) or an iPad running the same app in Relay mode. With direct mode on (an option in
Settings) the app calls it itself, with the user's own key. Past questions feed a practice web page
(QCM or fill-in-the-blank, French or English).

**The source of truth is [docs/BUILD_PLAN.md](docs/BUILD_PLAN.md):** architecture, API contract
(§6), data (§5), status of what is verified (§11). If code and plan disagree, fix one of them in
the same change. Never let them drift apart. Why the ask path is in Rust (`relay-rs/`), what was
measured and what is not verified is in [docs/BUILD_PLAN_RUST.md](docs/BUILD_PLAN_RUST.md).

## Layout

```
shared/              system_prompt.txt + answer_schema.json: read by BOTH relays. scanner_cases.json: test vectors
relay-py/            Python 3.12+ FastAPI relay (Mac), behind the Rust relay on 127.0.0.1:8001:
                     practice, search, history, web page, embeddings. Every ask too with ASKS_VIA=python.
  app/main.py        the application: logging, lifespan, the arrival stamp, routers, the web page
  app/config.py      environment → constants, deadline profiles, token signing
  app/users.py       the token check: one user read, cached, shared by every route
  app/routes/        HTTP only, one router per subject: asks, sessions, questions, practice, system,
                     accounts/ (the 20 account and sign-in routes, BUILD_PLAN §6.5: auth, me, and the common part)
  app/asks/          the ask itself: flights (what a retry joins), questions (the API's shape), run (run_ask, replay)
  app/grading.py     pure: is a practice answer right
  app/llm/           prompt, reply (answers-first scanner), pricing, and the backends: claude | openai_compatible | fake
  app/signin/        no SQL, no FastAPI: supabase (asks the project who signs in), passwords (scrypt), codes (invite, reset,
                     app, PKCE), challenges, id_tokens (Apple, Google), passkeys, throttle, validation
  app/store/         every SQL statement, one module per subject. db.py: the pool, the migrations
  app/photos.py      the S3 photo store      app/embeddings.py  the embedding model
  app/background.py  spawn(): background tasks that keep a reference
  app/account.py     command line: invite | reset | list | disable | enable
  app/pair.py        creates a user, prints the pairing QR      app/purge.py  retention
  app/web/index.html the relay's page: sign in, account, Connect an iPhone, practice (one file, no build step)
  migrations/        numbered .sql files, applied at startup
  tests/harness.py   environment, test database, relays as processes    tests/in_process.py  helpers of the in-process tests
  tests/test_api.py      in-process tests (fake model)
  tests/test_grading.py  the table of right and wrong practice answers (pure)
  tests/accounts/        every account route, the token rules, the command line, the logs: one file per subject
  tests/test_web.py      the page in Chromium: web_flow.js, and web_signin.js with a Supabase project (accounts/supabase_project.py).
                         What both share is in web_page.js. Skipped without Node and Playwright.
  tests/test_contract.py black-box contract tests: the SAME tests against Python, Rust, and Rust as a proxy
  tests/test_relay_rs.py process-level tests of the Rust relay (lock, kill -9, startup load, the two relays as one)
  tests/test_claude.py   both relays against a stand-in for the Messages API (no real call)
relay-rs/            Rust relay (Mac), the front door on port 8000: answers the ask path (fake,
                     anthropic) and passes everything else to the Python relay
  src/main.rs        startup only, top to bottom: single-writer lock, startup load, router
  src/app.rs         the state every route shares      src/routes.rs  healthz, warm, sessions
  src/proxy.rs       pass-through to the Python relay
  src/ask/           mod (the route, decide), form (the upload), flight, questions, run (run_ask, replay)
  src/llm/           mod (stream_answer, warm), reply (answers-first scanner), claude (Messages API over reqwest,
                     no SDK), fake
  src/store.rs       all SQL of the Rust relay     src/s3.rs  photo upload, signed by hand
  src/auth.rs        signed tokens                 src/config.rs  environment, deadline profiles
  src/timing.rs      stopwatch with named stages: where the time of an ask went (`stages=` in its log line)
  src/bin/burst/     load generator: burst | retry | dbhop (fake model, test database). Reads the stages.
ios/AskRelay/        SwiftUI app, iOS 18+, Swift 6: Scanner role
  Core/              Foundation only. Model/: AppModel (one extension per subject), AppSettings, AskItem, CaptureFlow,
                     Notice. Network/: RelayClient, RelayAddress, Transport, Wire + AccountWire (the DTOs of §6).
                     SignIn/: what the sign-in screen needs, PKCE
  Platform/          behind Core's seams: LiveEnvironment (URLSession), Keychain, Camera, Speaker
  Views/             SwiftUI, one screen or one reusable piece per file: Answer/, History/, Settings/, SignIn/,
                     MainTabs. Shared/: Theme (colours, radii, spacing) and what several screens use
  Relay/             the relay inside the app: RelayCore, TimeLimit, LLMClient, LLMReply, ModelSettings. Relay mode serves it
                     to other phones (HTTPServer, RelayHost, RelayModeView), direct mode to this app (DirectTransport)
ios/AskRelayTests/   Swift Testing. Core/ runs with `swift test`, on Linux too. CameraTests, RelayModeTests, RelayServerTests,
                     DirectModeTests, ThemeTests: Xcode only.
ios/Package.swift    builds Core and its tests without Xcode
ios/Tools/uicheck/   type-checks every app file on Linux against stand-ins for Apple's frameworks
ios/Tools/live-test.sh  the app's Core against both relays, running (database askrelay_live)
.github/workflows/ios.yml  Xcode build and tests on GitHub's Macs. Started by hand only. Never run.
docs/2026-12-10/connect_and_sign_in.html  the user's guide: accounts, passkeys, https, Xcode, the app
docs/2026-12-13/sign_in_and_supabase.html  how to let everyone sign in with Google, Apple or email (a Supabase project), the map of
                   every function, what latency costs; and prepared, not done: PostgreSQL on Supabase. Its patch and scripts:
                   docs/2026-12-13/supabase/
docs/2026-12-13/how_it_works.html  for developers: modules, flows, why it is fast, and a reader for the relay's log
docker-compose.yml   Postgres 17 + pgvector (5432), RustFS S3 (9000), both on 127.0.0.1
iphone-screen-llm-kit/  OLD prototype: reference only, do not edit
```

## Commands

```bash
docker compose up -d                                             # Postgres + S3
cd relay-py && uv sync
uv run uvicorn app.main:app --host 127.0.0.1 --port 8001         # Python relay, behind. Start it first: it applies migrations.
uv run pytest -q                                                 # fake model, db askrelay_test, bucket askrelay-test
uv run python -m app.account invite                              # a code to create an account (24 h, once)
uv run python -m app.account reset alice@example.com             # a code for a new password (1 h, once)
uv run python -m app.account list                                # also: disable | enable <email or name>
uv run python -m app.pair --name alice                           # user without an account + pairing QR + practice link
uv run ruff check . && uv run ruff format --check .              # style, and a docstring on every function
ASKRELAY_WEB_SHOTS=/tmp/shots uv run pytest -q tests/test_web.py # the page in a browser, with screenshots
uv run python -m app.purge [--session <uuid>]                    # retention

cd relay-rs
cargo build --release && cargo test --release && cargo clippy --release --all-targets -- -D warnings && cargo fmt --check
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
xcodebuild test -parallel-testing-enabled NO -project AskRelay.xcodeproj -scheme AskRelay -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath build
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
  the answer is out: beside the call, it slows every other ask of a burst. The photo store gets 3000 ms per ask, all
  pages together (`STORE_LIMIT` in `s3.rs`, `STORE_LIMIT_S` in `photos.py`), then `done` says `photos_stored: false`. `pre_model_us` (request
  headers in → model call) and `overhead_ms` (handler → model call) are stored per ask: a change
  that raises them is a bug. Measure with `burst`, three runs, cold (1 s idle between rounds), and
  with the Mac held awake (`caffeinate -is`).
- **Answers first.** The schema and prompt put `answers` before `reviews`. The `answer` event
  goes out the moment the scanner sees the array close. Don't reorder, don't add fields before it.
- **One contract, three implementations.** `relay-py/app/routes/` with `app/asks/`, `relay-rs/src/ask/` and
  `ios/AskRelay/Relay/RelayCore.swift` implement BUILD_PLAN §6. The Swift DTOs in `Core/Network/Wire.swift`
  and `Core/Network/AccountWire.swift` mirror it field for field (snake_case on the wire). Change all of
  them, the DTOs and the plan together. `relay-py/tests/test_contract.py` runs the same tests against the Python relay, the Rust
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
- **Idempotency:** every ask carries `Idempotency-Key`, which belongs to the user who sent it first (409 for anyone
  else). A retry joins the running ask, or replays a settled one (`answered`, `late`, `refused`). An ask that `failed`,
  or that a dead relay left `pending`, is not settled: the next request with its key runs it again under the same
  `ask_id`. Never two model calls at once for one key. Settle the key before `done` goes out: a phone can answer `done`
  at once. Tests cover this on both sides: keep them green.
- **PostgreSQL + pgvector for structured data, S3 API for photos.** No ORM, no second database.
  The relay talks to S3 only through `S3_ENDPOINT`, so the server behind it can change.
- **Only required data:** no raw provider replies, no thinking text. An `llm_calls` row keeps the
  reply only when it could not be parsed.
- **Migrations:** never edit an applied `migrations/*.sql`. Add `00N_description.sql`. The Python
  relay applies them at startup; the Rust relay only checks, and refuses to start without them.
- **Who may come in is one setting.** `SIGN_UP=open` (the default) lets anyone who reaches the relay make an account, `invite` asks
  for a code. The relay's own email form confirms nothing: beside a Supabase project it takes nobody without a code. Accounts are
  never joined by email.
- **Supabase is asked once per sign-in, by the Python relay** (`GET /user`), and its token is traded for the relay's own. Nothing
  else depends on it: not the ask path, not the Rust relay, not who is signed in already. An email account starts with the link of a
  mail: the page sends no password before the address is proved. A session that began with such a link (`amr`: `otp`, `recovery`)
  ends every earlier sign-in of that person. The relay refuses a user with a second factor, and an email nobody confirmed.
- **Auth fails closed.** Signed per-user tokens (`config.make_token`). The relay refuses to start
  without `RELAY_SECRET` (32+ characters). LLM keys live only in `.env` (Mac) or the Keychain
  (iPad relay, and a phone in direct mode, where the user typed their own). Otherwise a phone holds only
  relay tokens, in the Keychain. Never ship a key in the app.
- **Direct mode is a relay like any other to Core** (`RelayProfile.direct`, behind `HTTPTransport`). No second ask path:
  no `if isDirect` around a request, and no call to `LLMClient` outside `RelayCore`. It stores nothing on the device.
- **One uvicorn worker.** In-flight asks live in memory (see the `ponytail:` note in `app/asks/flights.py`).
- **Every model attempt writes an `llm_calls` row**, including errors, timeouts and refusals.
- **Never log** images, question text, answers or tokens. Log ids, model, status, timings.

## Claude API rules (`relay-py/app/llm/claude.py`, `relay-rs/src/llm/claude.rs`, `ios/AskRelay/Relay/LLMClient.swift`)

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

**Comments:** every function, public or private, test or not, says in Google style what it does in one short phrase.
Then 2 to 8 phrases in plain words say where it stands in the whole: who calls it and after what, what it hands over to, what
runs at the same time (a task, a thread, a lock), and the reason for an order or a limit. Then the type of each parameter and
of what it returns, with a few words on them where the name is not enough. Change the callers, and their phrases change with
them. One form per language:
- Python: docstring with `Args:`, `Returns:` / `Yields:`, `Raises:`, as `name (type): …`. `ruff` refuses a function without one.
- Rust: `/** … */`, never `///`, with the same `Args:` (``- `name` (`type`): …``) and ``Returns:`` sections. One sentence stays on
  one line; a longer comment has each line behind ` * `. The `//!` at the top of a file stays.
- Swift: `- Parameter name: `Type`, …`, `- Returns: `Type`, …`, `- Throws:`, so that Quick Help shows them.
- JavaScript: JSDoc, `@param {type} name …`, `@return {type} …`.

**Format:** 120 columns everywhere: `uv run ruff format .`, `cargo fmt`, `swift format -i -r -p AskRelay AskRelayTests`.

**Python:** raw SQL with psycopg 3 async, every query in `store/`, one module per subject. Callers write
`store.<subject>.<function>` and `signin.<subject>.<function>`. Module state (`store.db.pool`, `llm.fake.FAKE_TTFA_S`) is
read, and patched by tests, through its module, never imported by value. Async all the way: blocking
work (boto3, fastembed) goes through `asyncio.to_thread`, except the photo uploads, which have threads of their own
(`photos._upload_threads`): a photo store that hangs must not take the shared ones. Request builders (`anthropic_request`,
`openai_request`) stay pure so tests can check their shape.

**Swift:** Swift 6 strict concurrency, zero warnings. One `@MainActor @Observable` `AppModel`.
One screen or one reusable piece per file, named after it; a piece two screens use goes to `Views/Shared`.
Colours, corners and distances come from `Theme`. Forms and lists keep the system's rows: a row of our own colour loses
the highlight that answers a tap.
Core imports Foundation only and holds every request, rule and sentence shown to the user, each with a test that runs
under `swift test`.
Platform and Views hold what needs an Apple framework and stay thin: a view reads the model and calls it, nothing more.
async/await `URLSession`, Network.framework for the embedded server. No third-party packages.
Pure logic (SSE reader, multipart, HTTP parser, scanner, request bodies) stays free of UI so the
test target can cover it. The Xcode project uses synchronized folders: new files in
`ios/AskRelay/` join the target without editing `project.pbxproj`.

**Rust:** edition 2021, `cargo clippy -- -D warnings` clean. No `unwrap()` on a request path. Every
SQL statement in `relay-rs/src/store.rs`. Request builders stay pure, and the Claude stream is
read by a state machine fed one event at a time, so tests replay whole streams. No new crate when
one in `Cargo.toml` does the job: the photo upload is signed by hand, there is no AWS SDK.

**Web page:** one file, named sections in the style and in the script, no inline `style`, no external request. Colours
come from the tokens at the top (`paper`, `sheet`, `ink`, `soft`, `rule`, `pen`, `margin`, `right`, `warn`); the app's
`Views/Shared/Theme.swift` has the same ones: change them together. The red margin rule belongs to a question, nothing else.

**Simplicity:** the shortest change that is correct. No abstraction with a single implementation.
Mark deliberate shortcuts with a `ponytail:` comment naming the limit and the upgrade path.

## Testing

- Relay changes: `uv run pytest -q` must pass. A new branch in the ask path needs a test, and a
  contract-visible one needs it in `test_contract.py`, which starts both relays: build `relay-rs`
  first, or its Rust runs are skipped.
- A change to the Claude request or to how a reply is read needs its case in `test_claude.py`:
  both relays against a local stand-in for the Messages API. Free, and never the real API.
- Rust relay changes: `cargo test --release`, clippy, and the whole pytest suite.
- Shared test helpers live in `harness.py`, `in_process.py` or `accounts/helpers.py`: a test module never imports another.
  In `tests/accounts` every password, code or token goes through `secret()`: `test_log.py` searches the log for them, last.
- The tests run with `SIGN_UP=invite`, whatever the default is: `test_open_sign_up.py` and `web_signin.js` open the door.
- `fake:fail` in the note of an ask makes the fake model fail (`fake:ttfa=0.4` makes it slow). `harness.Gate` stands
  between a relay and the photo store: a test closes it to make the store hang.
- After patching a name in a test, check once that the test fails without the patch.
- A new test of timing or ordering: break the code once and watch it fail before trusting it.
- iOS changes: `swift test` must pass (in `ios/`, or the `swift:6.2` Docker line on Linux), and
  `sh ios/Tools/uicheck/check.sh` for a change to a screen. On a Mac, `xcodebuild test …` too:
  uicheck does not prove that Xcode builds the app. A contract change needs a test in
  `ContractTests`. A Relay mode change needs one in `RelayModeTests` (pure parts) or `RelayServerTests`
  (routes, through the real server), both Xcode only. Direct mode: `AppModelDirectTests` (Core) for the switch,
  `DirectModeTests` (Xcode only) for the engine behind it.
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
- The app's sign-in sheet and Safari do not share `localStorage` (seen in the simulator, iOS 27.2), so the link of a mail that was
  asked for in the app opens in "another browser". Confirming an address survives that. A reset link must not need anything that
  the first browser kept: that is why it is asked for without PKCE.
- `crypto.subtle` exists on https and localhost only: at `http://<mac>.local:8000` the page's PKCE method is `plain`.
- The iPad relay only runs while its app is on screen: iPadOS suspends it in the background.
- The Mac sleeping kills a session: run the relay under `caffeinate -i`. It also ruins a
  measurement without any error: a `burst` run that slept showed a 65 ms p95 and took 17 minutes.
- The Rust relay refuses to start before the Python relay has applied the migrations, and while
  another Rust relay holds the same database. Start Python first.
- MinIO no longer publishes images: the compose file uses RustFS, tag `latest` (pin it).
- `questions.embedding` is `vector(384)`. Another 384-d `EMBED_MODEL` needs only
  `UPDATE questions SET embedding = NULL`. Another dimension needs a migration.
- `xcodebuild test` clones simulators, several GB each, and can leave them in `~/Library/Developer/XCTestDevices`.
  `-parallel-testing-enabled NO` stops that. On 2026-12-13 they filled the disk: Docker died, and Postgres would not start
  until its damaged `postmaster.pid` was moved out of the volume.
- The text field of an alert ignores `axis: .vertical` and cuts the largest text sizes: use a sheet (`TryAgainSheet`). The
  keyboard of a sheet also squeezes the screen behind it: `AnswerView` ignores the keyboard's safe area.
- A button whose label is only a symbol needs `.contentShape(.rect)`: otherwise only the strokes answer a tap.
- `Tools/live-test.sh` runs on Linux. On a Mac, Docker Desktop's host network does not reach relays bound to 127.0.0.1
  (it needs a port forward inside the container). With one, both rounds passed on 2026-12-13.
- Safari cuts long choices when the list of choices is aligned on the quiz sheet's baseline. The browser tests run in
  Chromium only: look at a change to the quiz's styles in Safari.
- A device build needs a development team: set it in Xcode › Signing & Capabilities.
- `relay-py/.python-version` pins Python 3.12. On 3.15 `uv sync` and `uv run` fail: `onnxruntime` (under
  `fastembed`) has no wheel for it. No virtual environment to create or activate: `uv run` owns `relay-py/.venv`.
  uv takes the first 3.12 it finds, which can be Homebrew's: `uv sync --python <path>`, once, builds
  `relay-py/.venv` from a chosen interpreter, and uv keeps it.
