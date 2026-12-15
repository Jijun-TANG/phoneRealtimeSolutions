# AskRelay: Build Plan

Point an iPhone at a quiz question (on paper or on another screen), tap once, and get the
answer inside a deadline of 5, 10, 30 or 60 seconds, like a contestant in a general-knowledge
competition. A relay (this Mac, or an iPad) calls the vision LLM. Every question is stored, and
a practice web page lets users train on past questions.

| | |
|---|---|
| Status | Plan v2.2. Built on 2026-11-19. On 2026-12-07 the ask path moved to a Rust relay in front of the Python one ([BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md)). On 2026-12-10 the relay got accounts, passkeys and a sign-in page, and the app was rebuilt on a core that is tested on Linux (§3, §6.5). On 2026-12-13 the Answer tab got one row of four equal buttons and the app turns with the phone (§3.3). §11 says what is verified and what is not. |
| Supersedes | Plan v1.0 (2026-11-17) and `iphone-screen-llm-kit/` (screen-streaming prototype, only as a reference) |
| Owner roles | iOS developer · AI engineer · AI architect |

---

## 0. Assumptions and scope

**Assumptions** (change these first if any is wrong):

1. **Read, understand, analyse and answer in 1–30 seconds.** The program must be lag-free:
   after the tap, the request reaches the LLM almost instantly and everything that is not model
   inference takes close to zero time. One question at a time waits for its answer: those sent
   meanwhile stand in line on the phone and go out one by one. The model reads
   the text in the image, recognises the kind of question (multiple choice, or a blank to fill)
   and writes the answer. The wait is bounded by a deadline: `RESPONSE_WAIT_MAX_SECONDS`,
   default 10, selectable 5 / 10 / 30 / 60.
2. **The input is the iPhone camera, not the iPhone's own screen.** The questions sit on paper
   or on another device. ScreenCaptureKit, ReplayKit and the frame-gating logic of the old kit
   are dropped.
3. **The relay is this Mac or an iPad, and the user picks the relay device in the app.**
   Each user has one question request open at a time. Several users can be connected at once,
   each in their own session. Devices are on the same Wi-Fi or on a Tailscale tailnet.
   Since 2026-12-15 the app can also do without a relay, as an option for someone with an API key of their own:
   **direct mode** (§3.5).
4. **Purpose: study, tutoring, and showing how efficiently AI answers logical and linguistic
   questions.** Every answer comes with a short explanation. For a wrong choice there is just
   one phrase naming the key error. The app always shows a visible session screen while in use.
   There are no stealth features.

**In scope for v1:** iOS app (one tap → answer → review), relay (a Rust front door for the ask path, FastAPI behind it), PostgreSQL + pgvector,
local S3 storage for photos, Claude as the default model, OpenAI, OpenRouter and Grok as
alternatives, and any running agent that exposes an OpenAI-compatible port (Hermes, for example).
Session history, semantic search over past questions, a practice web page, data retention, and
only the data that is required.

**Expected in v1, and where the plan covers it:**

| Expected | What v1 does | Section |
|---|---|---|
| Low-latency responses | Everything except model inference is near zero: one tap grabs the current camera frame, storage writes run beside the LLM call and never before it, connections are kept warm, and the answer is streamed first. Overhead is measured on every ask. | §3.4, §4.3, §4.6 |
| After the answer: the question's original text and a semantic answer to review | The stream delivers the answer first, then a review: transcribed question, choices, short explanation, key-error phrases | §4.4, §6.3 |
| Accounts, multi-user, multi-device | Each user has a signed token and their own sessions. The relay is fully async, so concurrent users write concurrently. | §4.3, §5, §8 |
| Unstructured data storage | A local S3 store (RustFS) holds the question photos | §5.1 |
| Practice web UI | Past questions as a quiz: 4-choice QCM or a blank to fill, French or English, with the same countdown | §7 |
| Relay on Mac or iPad | The app keeps a list of relays and the user picks one. An iPad runs the app in Relay mode. | §3.5 |
| No relay at all | Direct mode, an option in Settings: the app asks the model itself, with the user's own key. | §3.5 |

**Not in v1, with the condition that brings each one back:**

| Skipped | Add it when |
|---|---|
| On-device OCR (Vision) | you want a semantic answer cache before calling the LLM |
| Semantic answer cache | the same questions come back often (check `questions` similarity stats) |
| A second model racing the first (hedging) | measured p95 time-to-answer misses the deadline |
| Cloud hosting of the relay | neither the Mac nor the iPad can stay on during sessions |
| Multi-page document scanner (VisionKit) | questions span several paper pages |
| Manual URL/token entry screen | QR pairing proves insufficient |
| Admin web UI | the SQL views in §5.4 stop being enough |
| Postgres, search and practice on the iPad relay | the iPad must work for weeks without the Mac (today it keeps a local history only) |

---

## 1. Architecture overview

### 1.1 Components

```mermaid
flowchart LR
  subgraph Phone["iPhone: AskRelay app, Scanner role"]
    CAM[Camera: latest frame on tap<br/>1568 px JPEG, no EXIF] --> RC[RelayClient<br/>URLSession, SSE]
    RC --> UI[Countdown, answer, review, speech]
  end

  subgraph Mac["Mac relay (full): two processes"]
    RS["relay-rs, port 8000<br/>the ask path: sessions, asks<br/>Claude or fake"] -- "everything else<br/>127.0.0.1:8001" --> API[FastAPI app<br/>main.py, routes/, asks/]
    API --> LLM[llm/<br/>anthropic / openai-compatible / fake]
    API --> ST[store/, photos.py]
    RS --> PG[(PostgreSQL 17<br/>+ pgvector)]
    RS --> S3[(RustFS, local S3<br/>question photos)]
    ST --> PG
    ST --> S3
    ST --> EMB[fastembed<br/>multilingual, 384-d]
    API --> WEB[Practice web page]
  end

  subgraph Pad["iPad relay (lite): AskRelay app, Relay role"]
    SRV[Embedded HTTP server] --> SLLM[LLM client in Swift]
    SRV --> LOC[(Local history<br/>JSON + photos)]
  end

  RC -- "HTTP on LAN or HTTPS via Tailscale<br/>Bearer token, Idempotency-Key, SSE back" --> RS
  RC -. same contract .-> SRV
  RS -- HTTPS --> ANT[Anthropic]
  LLM -- HTTPS --> ANT
  LLM -- HTTPS --> OAI[OpenAI / OpenRouter / xAI Grok]
  LLM -- "HTTP, local port" --> AG[Running agent<br/>Hermes :8642]
  SLLM -- HTTPS --> ANT
  RC -. "direct mode: the same engine inside the iPhone app,<br/>no server, nothing stored" .-> ANT
```

### 1.2 One question, end to end

```mermaid
sequenceDiagram
  autonumber
  actor U as User
  participant A as iPhone app
  participant R as Relay
  participant L as LLM provider
  participant D as Postgres
  participant S as S3 (RustFS)

  Note over A,R: session open, connections warm (POST /v1/warm every 25 s)
  U->>A: Tap Ask (deadline 10 s)
  A->>A: grab current frame, JPEG 1568 px (about 40 ms)
  A->>R: POST /v1/sessions/{id}/asks (multipart, Idempotency-Key, deadline_s)
  R->>R: verify token, validate image (no I/O)
  R->>R: session + idempotency check, from memory (the Python relay: one DB round trip)
  R-->>A: SSE accepted {ask_id, model}
  par critical path
    R->>L: image + prompt + schema (stream)
  and off the critical path
    R->>D: insert asks (pending)
  end
  L-->>R: {"answers":[{"answer":"B"...}]  (first tokens)
  R-->>A: SSE answer {answers, ttfa_ms}
  R->>S: put photo (starts once the answer is out, 3 s at most)
  A-->>U: answer in large type, countdown stops, optional speech
  L-->>R: ..."reviews":[...]} (rest of the stream)
  R-->>A: SSE review {questions: text, choices, explanation, key errors}
  R->>D: insert llm_calls + questions, ask → answered
  R-->>A: SSE done {status, ttfa_ms, total_ms, overhead_ms, photos_stored}
  R-)D: background: the Python relay embeds question_text
  Note over A,R: no answer by the deadline → SSE timeout, the answer is shown as late when it arrives
```

### 1.3 Architecture decisions

| # | Decision | Why | Rejected alternatives |
|---|---|---|---|
| D1 | **One tap = capture + send.** The app keeps the newest camera frame (`AVCaptureVideoDataOutput`) and encodes it on tap. | No shutter delay and no review step: capture costs tens of milliseconds, which the deadline requires. | VisionKit document scanner (several steps per question); `AVCapturePhotoOutput` (better pixels, but hundreds of milliseconds of capture and resize) |
| D2 | **One POST per ask, answered as a Server-Sent Events stream** | The answer can be shown the moment the model has written it, seconds before the explanation is finished. Still plain HTTP: curl-friendly, retryable. | Request/response JSON (the user waits for the whole explanation); WebSocket (reconnection logic for no gain) |
| D3 | **Idempotency-Key per ask, with event replay** | Flaky Wi-Fi leads to retries. A retry joins the running ask, or replays the result once the ask is settled (answered, late or refused), without a second LLM call. An ask that failed is not settled: the next request with its key asks the model again, under the same `ask_id`. Never two LLM calls at once for one key. | Hoping retries don't happen |
| D4 | **The relay holds every LLM secret.** The phone only holds its own relay token. One exception: the key a user types for direct mode (D18). | A key in an app bundle can be extracted. Switching provider or model needs no app release. | Calling the LLM directly from the phone with a key that ships in the app |
| D5 | **PostgreSQL 17 + pgvector** for all structured data | Relations (users → sessions → asks → questions → attempts), JSONB for choices, HNSW vectors for search. One system, one backup. | MongoDB (still needs relations and vectors); a dedicated vector DB (a second system for far less than a million vectors) |
| D6 | **Photos in a local S3 store (RustFS)**, key + sha256 in the DB | Required: unstructured data lives in object storage. The relay only speaks the S3 API, so any S3-compatible server works. | `bytea` in Postgres (bloat); plain files (no S3 API, harder to move to real S3 later) |
| D7 | **Local multilingual embeddings (fastembed, 384-d)** | Questions are in French or English. Question text never leaves the Mac for embedding. No extra key, no cost. | An embeddings API (another provider and another data flow) |
| D8 | **One single-turn LLM request per ask, with no earlier Q&A as context** | Quiz questions stand alone. Fewer input tokens means a faster first token, and every request is retry-safe. | Sending session context (slower, and rarely useful for a quiz) |
| D9 | **Structured output, answers first** (`{"answers": [...], "reviews": [...], "issues": [...]}`) | The first tokens the model writes are the ones the user acts on. A small scanner emits the `answers` array as soon as it closes. | Free text (needs parsing, starts with a preamble); explanation before answer (the user waits) |
| D10 | **Two LLM backends**: native Anthropic SDK for Claude, one OpenAI-compatible client for OpenAI, OpenRouter, xAI and local agents | Claude needs its own SDK for `output_config`, thinking control and refusal fallbacks. Everything else speaks chat completions. Rust has no official SDK: `relay-rs` builds the same request by hand, and a test compares it with the SDK's. | One generic shim (loses Claude features); a plugin framework (overkill) |
| D11 | **Pairing through a QR deep link**, and a saved **list of relays** to pick from | No QR scanner code in the app: `.onOpenURL` handles it. The link carries the relay's name and kind (mac or ipad). | Typing a long token; Bonjour discovery plus manual token entry |
| D12 | **The deadline picks a profile** (model + effort) on the relay | A 5-second budget and a 60-second budget call for different thinking depth. The phone only sends `deadline_s`. | One fixed model and effort (too slow for 5 s, or too shallow for 60 s) |
| D13 | **The iPad relay is the same app in Relay mode**: an embedded HTTP server with the same contract | An iPad can't run Python, Docker or Postgres. Reusing the contract means the Scanner role doesn't care which relay it talks to. | A second iPad-only protocol; pretending the Python relay could run on iPadOS |
| D14 | **Signed per-user tokens** (`user_id.HMAC(RELAY_SECRET, user_id:version)`) | Multi-user without storing token plaintext. The same QR works for all of a user's devices. Bumping `token_version` revokes. | One shared token (no users); random tokens in the DB (lost plaintext means re-pairing every device) |
| D15 | **Nothing is written before the LLM call starts** | The `asks` insert runs beside the model call. The photo upload starts once the answer is out: uploaded beside the call, it slowed every other ask of a burst (30 phones at once, 2026-12-07: median 19.5 → 12.1 ms, p99 74 → 25 ms). The only I/O before the call is one local DB round trip. | Persist-then-call (adds disk and network time to every answer); upload beside the call (what v2.0 did) |
| D16 | **The ask path is answered by a Rust relay (`relay-rs`), held to the same contract** | At 30 simultaneous asks no Python variant holds 10 ms before the model call, and Rust alone does not either: the database round trip and the upload were in the way. The Rust relay is the single writer of asks (a Postgres advisory lock), loads every key at startup and checks idempotency from memory: 2.5 ms median, 8.6 ms p95. Details and measurements: [BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md). | Staying in Python (floor: 5.8 ms median and 11.1 ms p95 with no check and no photo); a full rewrite (the budget only touches the ask path) |
| D17 | **Two processes on the Mac: Rust in front on port 8000, Python behind on 127.0.0.1:8001** | Only the ask path had to move. Practice, search, the web page, embeddings and the OpenAI-compatible providers stay in Python, reached through the Rust relay, which passes those requests on as streams. Phones and pairing links keep port 8000. `ASKS_VIA=python` makes the Rust relay pass everything on: the way back is one setting. | Python in front, handing asks to Rust (the slow part would still stand before the fast one); a third program as the proxy (one more thing to run); porting every route (weeks of work for routes that have no deadline) |
| D18 | **Direct mode: `RelayCore` answers inside the app, behind the `HTTPTransport` seam.** To Core it is one more relay, at `direct://this-device` | Someone with a key of their own needs no Mac. The ask flow, the line, Try again, the deadlines and the events are the code of a real relay, so there is no second ask path to keep equal. The key is the user's own, typed in Settings and kept in the Keychain: none ships with the app. | A second ask path in `AppModel` that calls `LLMClient` (the contract a fourth time); Relay mode's server on 127.0.0.1 (a listener and the local-network alert, for one caller in the same app); an entry in the list of relays (off would have to guess which relay to go back to) |

---

## 2. Repository layout

```
phoneRealtimeSolutions/
├── CLAUDE.md
├── README.md
├── docs/
│   ├── BUILD_PLAN.md             ← this file
│   ├── BUILD_PLAN_RUST.md, BUILD_PLAN_MULTIPROCESS.md
│   ├── 2026-12-07/run_time_testing_instructions.html   ← every program, in the order you start it
│   ├── 2026-12-10/connect_and_sign_in.html + img/      ← accounts, passkeys, the iPhone, Xcode on a free Apple ID
│   └── 2026-12-13/how_it_works.html                    ← for developers: modules, flows, latency, a reader for the relay's log
├── .github/workflows/ios.yml     ← Xcode build + unit tests on a macOS runner. Started by hand only.
├── iphone-screen-llm-kit/        ← previous prototype: reference only, never edited
├── docker-compose.yml            ← Postgres 17 + pgvector, RustFS (S3)
├── .env.example
├── .gitignore
├── shared/                       ← one source of truth for both relays
│   ├── system_prompt.txt
│   ├── answer_schema.json
│   └── scanner_cases.json        ← test vectors: the Python and the Rust answer scanner must agree on them
├── relay-py/                     ← the Python relay: behind the Rust one, on 127.0.0.1:8001
│   ├── pyproject.toml
│   ├── migrations/001_init.sql, 002_pre_model.sql, 003_accounts.sql, 004_supabase.sql
│   ├── app/
│   │   ├── main.py               ← the application: logging, lifespan, arrival stamp, routers (asks first), the web page
│   │   ├── config.py             ← environment → constants, deadline profiles, token signing
│   │   ├── users.py              ← the one place a token is checked (cached row, re-read rule)
│   │   ├── routes/               ← HTTP only: asks, sessions, questions, practice, system, accounts/ (the 20 routes of §6.5: auth, me, common)
│   │   ├── asks/                 ← flights (events a retry joins), questions (the API's shape), run (run_ask, replay)
│   │   ├── llm/                  ← prompt, reply (answer scanner), pricing; backends claude, openai_compatible, fake
│   │   ├── signin/               ← passwords, codes, challenges, id_tokens, passkeys, throttle, validation. No SQL, no FastAPI.
│   │   ├── store/                ← every SQL statement: db (pool, migrations), then one module per subject
│   │   ├── photos.py, embeddings.py   ← the S3 photo store; the embedding model
│   │   ├── grading.py, background.py  ← is a practice answer right; tasks that keep a reference
│   │   ├── account.py            ← command line: invite, reset, list, disable, enable
│   │   ├── pair.py               ← creates a user without an account and prints the pairing QR
│   │   ├── purge.py              ← retention: old sessions, their photos, expired codes
│   │   └── web/index.html        ← sign-in, account and practice page (one file, no build step)
│   └── tests/
│       ├── harness.py, in_process.py, conftest.py   ← environment, test database, relays as processes; shared helpers
│       ├── test_api.py           ← 28 tests in process: fake model, test database, test bucket
│       ├── test_grading.py       ← 117 cases: the table of right and wrong practice answers
│       ├── accounts/             ← 183 tests in process, one file per subject: every account route, a software passkey authenticator, the command line
│       ├── test_contract.py      ← 26 black-box tests, run three times: Python, Rust, Rust as a proxy
│       ├── test_relay_rs.py      ← 15 process-level tests of the Rust relay (lock, kill -9, startup, what a key means after a restart, the two relays as one, tokens that change)
│       ├── test_claude.py        ← 31 tests: both relays against a stand-in for the Messages API
│       └── test_web.py, web_flow.js  ← the page in Chromium (Node + Playwright, a virtual authenticator), against Python and through Rust
├── relay-rs/                     ← the Rust relay: the front door on port 8000 (BUILD_PLAN_RUST.md)
│   ├── Cargo.toml, rustfmt.toml
│   └── src/
│       ├── main.rs               ← startup, top to bottom: single-writer lock, startup load, router
│       ├── app.rs, routes.rs     ← the state every route shares; healthz, warm, sessions
│       ├── proxy.rs              ← pass-through to the Python relay
│       ├── ask/                  ← mod (the route, decide), form (the upload), flight, questions, run (run_ask, replay)
│       ├── llm/                  ← mod (stream_answer, warm), reply (answer scanner), claude (Messages API), fake
│       ├── auth.rs, config.rs    ← signed tokens (cached row, re-read rule); environment and deadline profiles
│       ├── store.rs, s3.rs       ← every SQL statement; photo upload signed by hand
│       ├── timing.rs             ← stopwatch with named stages, one per ask (§4.6)
│       └── bin/burst/            ← load generator: burst, retry, dbhop
├── .claude/launch.json           ← starts both relays from the Claude Code preview: `relay` (8000), `relay-python` (8001)
└── ios/
    ├── AskRelay.xcodeproj        ← builds the app: every file under AskRelay/ (synchronized folders)
    ├── Package.swift             ← builds and tests AskRelay/Core alone, with `swift test`, on Linux or macOS
    ├── Info.plist                ← URL scheme, local networking, Bonjour service
    ├── AskRelay/
    │   ├── AskRelayApp.swift     ← @main, the root view: route switch, links, the notice banner
    │   ├── PrivacyInfo.xcprivacy
    │   ├── Core/                 ← Foundation only: compiles and is tested on Linux
    │   │   ├── Model/            ← AppModel, the one @Observable model, with one extension per subject (first contact, sign-in,
    │   │   │                       refused token, account, asks, direct mode, history, links); AppSettings, AskItem; CaptureFlow: take a photo →
    │   │   │                       confirm → send, as a pure state machine; Notice: every sentence the app can show for a failure
    │   │   ├── Network/          ← RelayClient (every request), Transport (the seams: HTTPTransport, SecretStore, AppEnvironment),
    │   │   │                       Wire, AccountWire, WireDate (the DTOs of §6, the SSE reader, errors), RelayAddress
    │   │   └── SignIn/           ← what the sign-in screen needs; Google and passkey web sign-in, PKCE; SHA256
    │   ├── Platform/             ← Apple frameworks behind the seams
    │   │   ├── LiveEnvironment.swift  ← URLSession transport, Keychain, UserDefaults
    │   │   └── Camera.swift, Keychain.swift, Speaker.swift
    │   ├── Views/                ← SwiftUI only: no request, no rule. One screen or one reusable piece per file
    │   │   ├── Answer/, History/, Settings/, SignIn/, MainTabs.swift
    │   │   └── Shared/           ← Theme.swift (the tokens of §3.6) and the pieces several screens use
    │   └── Relay/                ← the relay inside the app: RelayCore, TimeLimit, LLMClient, LLMReply, ModelSettings. Served to other
    │                               phones by Relay mode (HTTPServer, RelayHost, RelayModeView), to this app by DirectTransport
    ├── AskRelayTests/
    │   ├── Core/                 ← Swift Testing, run by `swift test` and by Xcode: 306 tests in 29 suites, plus
    │   │                           LiveRelayTests.swift: 12 tests, Linux only, skipped unless relays are really up
    │   ├── CameraTests.swift     ← a camera frame becomes an upright photo, cut like the preview, however the phone is held. Xcode only.
    │   ├── ThemeTests.swift      ← contrast of every colour of words, light and dark; the share the deadline bar shows. Xcode only.
    │   ├── RelayModeTests.swift  ← Relay mode: HTTP parser, time limit, scanner, profiles, Claude request. Xcode only.
    │   ├── DirectModeTests.swift ← direct mode from the app model's request to the model's answer, inside the app. Xcode only.
    │   └── RelayServerTests.swift ← Relay mode as a phone meets it: the real routes behind the real HTTP server, on a port of the simulator. Xcode only.
    └── Tools/
        ├── uicheck/              ← type-checks Platform/, Views/ and Relay/ on Linux against hand-written stand-ins for Apple's frameworks
        └── live-test.sh          ← starts both relays on a database of their own and runs LiveRelayTests against them
```

**Reused from `iphone-screen-llm-kit/`:** `Speaker` (speech with audio ducking), the bearer-token
helper (now fail-closed and per user), and the OpenAI-compatible client setup. Dropped: frame
diffing, motion gating, SKIP handling, WebSocket.

---

## 3. iOS app (AskRelay)

### 3.1 Platform and stack

| Item | Choice |
|---|---|
| Devices | Universal: iPhone and iPad, upright and on their side. Deployment target iOS 18.0. |
| Toolchain | Xcode 26 or later, Swift 6 language mode, strict concurrency |
| UI and state | SwiftUI, Observation (`@Observable`), one `@MainActor` `AppModel` in `Core/`, which imports Foundation only (§3.3) |
| Networking | `URLSession` async/await and `bytes(for:)` for SSE, behind the `HTTPTransport` protocol. No third-party packages. |
| Capture | `AVCaptureSession` + `AVCaptureVideoDataOutput` (newest frame on tap). Frames stay as the sensor delivers them: the preview, and the one frame taken, are turned upright for the way the screen is held (`cameraTurn`). The preview watches the scene's `effectiveGeometry`, not the layout: a flip from one landscape to the other changes no size. `PhotosPicker` for a photo from the library: it follows the same path as a photo taken. A built-in demo question when there is no camera (simulator). |
| Sign-in | Email and password over the relay's API. `ASWebAuthenticationSession` (through SwiftUI's `webAuthenticationSession`) for Google and for the relay's passkey page. `AuthenticationServices` for Sign in with Apple. |
| Embedded relay | Network.framework `NWListener` (Relay mode) |
| Speech | `AVSpeechSynthesizer` through the reused `Speaker` |
| Secrets | Keychain for relay tokens (behind the `SecretStore` protocol) and, in Relay mode and direct mode, the LLM API key. The phone never stores a password. |

### 3.2 Info.plist

| Key | Value | Why |
|---|---|---|
| `NSCameraUsageDescription` | "Point the camera at the question you want answered." | camera |
| `NSLocalNetworkUsageDescription` | "Connect to your AskRelay relay on this network." | reaching the relay on the LAN, and accepting phones in Relay mode |
| `NSBonjourServices` | `_askrelay._tcp` | Relay mode advertises itself, which also triggers the local-network prompt |
| `NSAppTransportSecurity` → `NSAllowsLocalNetworking` | `YES` | plain HTTP to `*.local` names and LAN addresses. Not needed with Tailscale HTTPS. |
| `CFBundleURLTypes` | scheme `askrelay` | the links of §6.5: pairing, the page's QR code, invite and reset codes |

The orientations are build settings of the app target, not lines of `Info.plist`: the iPhone turns to
portrait and both landscapes, the iPad to all four.

Plain http is allowed for local names and addresses only: the app says so when another address is
typed with `http://`. `PrivacyInfo.xcprivacy` declares no tracking, no collected data and one
accessed API (`UserDefaults`). There is no entitlements file: Sign in with Apple needs one, and a
paid membership (the guide of 2026-12-10, section 9).

### 3.3 Layers, screens and the capture flow

**Three layers** (rebuilt on 2026-12-10; the app before that was one `AppModel.swift` and two views).

| Layer | Folder | May import | Holds |
|---|---|---|---|
| Core | `ios/AskRelay/Core` | Foundation | The one `AppModel`, every request (`RelayClient`), the DTOs of §6, `CaptureFlow`, every sentence shown for a failure (`Notice`, `SignInError`). It reaches the world only through `AppEnvironment`: an `HTTPTransport`, a `SecretStore`, a `UserDefaults`, a clock. |
| Platform | `ios/AskRelay/Platform` | Apple frameworks | What stands behind those seams on a device: the `URLSession` transport, the Keychain, the camera, speech. |
| Views | `ios/AskRelay/Views`, `AskRelayApp.swift` | SwiftUI, UIKit | Screens. A view reads the model and calls its methods. It makes no request and holds no rule. |

**The rule:** a request, a rule or a sentence for the user goes in Core, with a test that runs on
Linux (`swift test`). Whatever needs an Apple framework goes in Platform or Views and stays thin.
No view switches over a Core enum, except the root view over `model.route` and `AskCard` over
`item.phase` (`ViewContractTests.swift` spells out every member the views may use).

The app has two roles: **Scanner** (default) and **Relay** (an iPad other phones pair with, §3.5).
In the Scanner role `model.route` decides the screen:

```
welcome ──an address typed, or a link opened──▶ signIn ──signed in──▶ tabs: Answer · History · Settings
   ▲                                              ▲                        │
   └────────── the relay was removed ─────────────┴── sign out, or a token the relay ends ──┘
```

Direct mode goes from `welcome`, or from Settings, straight to `tabs`, and needs no relay and no sign-in (§3.5).

| Screen | File | What it does |
|---|---|---|
| Welcome | `WelcomeView` | No relay yet: the relay's address and **Continue**, the three steps of the QR code, **Ask the model without a relay** (direct mode), **Use this device as a relay**. |
| Sign in | `SignInView` | One relay. Where its page signs everyone in (a Supabase project, §6.5): **Continue with Google or email**, which opens that page in the system's sign-in sheet, and **Use a password made on this relay** for the forms below. Else the forms at once: **Sign in** or **Create account** (name, email, password, and an invite code where the relay wants one), **Forgot password?**, **Sign in with a passkey** (https only), Sign in with Apple and **Continue with Google** when the relay offers them, the http warning, **Use another relay**. |
| Answer | `Views/Answer/` (`AnswerView`, `CameraArea`, `AnswerControls`, `AskCard`, `TryAgainSheet`) | The camera, the cards, and one row of four buttons of one size (56 pt): photo library, photo, check mark (send), light. None ever moves; one that has nothing to do now is grey. **Retake** / **Add page** appear above the row with a photo on screen. Upright, the camera is above the cards; on its side, it is to their left. |
| History | `HistoryView`, `SessionDetailView` | Sessions that have questions, a session's asks with their reviews and photo (first page), search by meaning. |
| Settings | `SettingsView` | Account, Relay (status, other relays, **Start a new session**, **Open the practice page**), Direct mode (the switch; with it on the provider, the key and the model, and no Account), Capture (**Confirm before sending**, photo size, haptics), Answers (the time limit, 5 / 10 / 30 / 60 s: the only place to change it; speak answers), LLM settings, Relay mode, About. |
| LLM settings | `LLMSettingsView` | Subject, custom instruction, language of the explanations; the provider and the model of each time limit, read only: the Mac chooses them (`PROFILE_*`). With a device in Relay mode, and in direct mode, the subject is grey: that relay does not use it. |
| Account | `AccountView` | Name, email, sign-in methods, passkeys (read only: they are added and removed on the relay's page), change the password, **Sign out**, **Sign out everywhere**, **Delete the account**. |
| Relays | `RelaysView` | Saved relays, add one by address, remove one. |

A notice banner sits above every screen (`NoticeBanner`): the sentence, and where they apply
**Retry**, **Open Settings** and **Test in Safari**. A link to a relay the phone does not know asks
first: "Connect to <host>? Only continue if this is your own relay."

**The capture flow** (`CaptureFlow`, a pure state machine):

```
confirmation on (default)
  aiming ──photo button──▶ capturing ──the photo──▶ reviewing ──check mark──▶ the ask ──▶ aiming
                                                       ├── Retake ───▶ aiming   (the last page is dropped)
                                                       └── Add page ─▶ aiming   (pages kept, 4 at most)
confirmation off
  aiming ──photo button──▶ capturing ──the photo──▶ the ask ──▶ aiming      (the check mark stays grey)
```

* The deadline clock starts at the check mark with the confirmation on, and at the shutter tap with it
  off.
* **The line:** one question at a time waits for its answer. The camera and the check mark are never blocked: a question
  sent meanwhile stands in line (`AppModel.queue`; its card says "Next in line", "Number 2 in line") and goes out the
  moment the one before it has its answer, or ends. Its deadline clock starts then. The place belongs to one ask
  (`AppModel.asking`): the end of an older review frees nothing.
* **While waiting:** a countdown ring. Past the limit: "Time's up. Still waiting for the answer."
* **Answer card:** the answer in very large type (the choice letter, or the word to fill in),
  then the time from the tap with the deadline bar (§3.6), and a breakdown line:
  `Model 2.9 s · everything else 0.3 s · <model>`. A late answer is marked "late", its bar full and red.
  History shows the same bar above each past photo, red whenever the answer took longer than the limit.
* **Review card** (arrives after the answer): the question's text, the choices with the correct
  one marked in the red margin and the key-error phrase under each wrong one, the short explanation, the confidence
  (below 0.6 shows "Low confidence: check this"), and any `issues` such as "blurry".
* When the relay could not store the photos (`photos_stored: false`, §6.3), the card keeps its answer and says under it
  "Photo store failed to respond." with **Try again** (the same request again, beside whatever else runs: the relay replays
  the ask without the model and stores the photos) and **Quit** (the photos are dropped, the answer stays).
* A failed ask keeps its key: two automatic retries on a network error (after 400 ms and 1.5 s),
  then **Try again** on the card. It opens a sheet (`TryAgainSheet`) with one optional field for words to the model,
  **Cancel** and **Send**. The words go out in `note`, on a line of their own behind the note the ask had, or behind "Answer
  the question(s) in the photo." when it had none; they are trimmed and cut to 500 characters. An empty field asks again as
  it was. After another failure the field shows the last words, and new ones take their place.
  Sent, the ask starts afresh, with a new countdown, and stands in line like any other. The relay runs an ask that failed
  again, with the new note, and replays one it has answered: the words are not used then. A refusal of the model is final:
  no Try again.
* A 401 on a call with the token makes the app ask `GET /v1/me` once. Only a 401, 404 or 405 there
  removes the token and shows the sign-in screen; a 502, a 5xx or a network error never signs
  anyone out.
* First contact with a local address: iOS shows its local-network alert at the first request and
  can fail it. The app keeps the address or the link's code, retries once after 2 s and once when
  it comes back to the front, for 120 s.
* During a session `isIdleTimerDisabled = true`, so the screen doesn't lock.
* A session is opened when the Answer tab appears, once per launch and per relay. "Start a new
  session" in Settings, and a new subject, open another.

Deferred, and said so: an app icon, French text in the app, a layout made for the iPad (it uses the
iPhone's two). On the three tabs the notice lies over the top of the screen until it is closed, so a long one hides part
of the camera picture: giving it its own space would make answer mode wider than high on a small phone and switch its layout.

### 3.4 Latency rules on the phone

| Rule | How |
|---|---|
| No capture delay | The newest video frame is kept in memory. On tap it is turned upright, cut to what the preview shows, scaled to the chosen long edge and JPEG-encoded off the main thread (target: under 50 ms). |
| Small upload | 1568 px long edge, JPEG quality 0.7: about 250–400 KB, and about 2–2.5k image tokens, which also shortens the model's time to first token |
| Warm connections | When the Answer tab appears and every 25 s after, `POST /v1/warm` keeps phone → relay and relay → provider connections open. `RelayCore` does the second half too since 2026-12-15, for Relay mode and direct mode: at most once every 20 s |
| The session exists before the first tap | The session is created when the Answer tab appears, not on the first ask. If the relay has forgotten it (404), the app opens a new one and sends the same ask again. |
| Answer first | The UI reacts to the SSE `answer` event. It doesn't wait for `review` or `done`. |
| The confirmation costs no model time | With **Confirm before sending** on, the photo waits on the phone and the deadline starts at the check mark. With it off, one tap takes the photo and sends it. |
| Measured, not assumed | The app times tap → answer. The relay reports `ttfa_ms` (its own time to the answer) and `overhead_ms`. The card shows the difference. The phone's capture time travels in `X-Client-Prep-Ms` and is stored. |

`URLSession.AsyncBytes.lines` drops empty lines, so the SSE reader doesn't rely on the blank line
between events: it dispatches on each `data:` line with the last `event:` name it saw.

### 3.5 Relay mode on the iPad

An iPad can't run the Python relay, so the app itself contains a small relay with the same HTTP
contract (§6, without §6.5: an iPad relay has no accounts and is paired with its QR code).
Choosing "Use this device as a relay" on the Welcome screen or in Settings:

1. starts an HTTP listener (default port 8010) and advertises `_askrelay._tcp`;
2. shows a pairing QR code (`askrelay://pair?url=http://<ipad-address>:8010&token=…&name=…&kind=ipad`);
3. asks for the LLM provider and API key (stored in the iPad's Keychain);
4. shows a live log of asks: status, time limit, time to the answer, model. Never a reason: the provider's or the model's
   words may repeat the question or the note. The phone's card has it.

| Capability | Mac relay | iPad relay |
|---|---|---|
| Answer and review stream, deadlines, profiles, idempotent retries | yes | yes: the time limit is `Relay/TimeLimit.swift` |
| The `note` of an ask: instruction, language, words of Try again | yes | yes (not with the demo model) |
| The subject of a session | yes | no: it is ignored |
| `photos_stored` in `done` | yes | no: it has no photo store and leaves the field out |
| Providers | Anthropic, OpenAI, OpenRouter, xAI, local agent | Anthropic, OpenAI-compatible (set the URL), fake |
| Storage | PostgreSQL + pgvector + S3 | local JSON history + photo files |
| Users | accounts (email, passkeys, Apple, Google) and signed token per user | one token for the device |
| Semantic search, practice web page | yes | no (use the Mac relay) |
| Runs in the background | yes | no: iPadOS suspends it, so keep the app open |

The prompt and the JSON schema come from `shared/`, which both relays read, so they can't drift.

#### Direct mode: no relay

An option for someone with an API key of their own: **Ask the model without a relay**, in Settings and on the Welcome
screen. The question goes from the phone to the provider, and the answer is read on the phone.

```
AppModel ─▶ RelayClient ─▶ DirectTransport ─┬─ direct://this-device ─▶ RelayCore ─▶ LLMClient ─▶ the provider (HTTPS)
                                            └─ http(s)://…          ─▶ URLSession ─▶ a Mac or an iPad
```

It is the engine of Relay mode without the server, the port, the QR code and the local-network alert. `AppModel.isDirect`
makes `activeRelay` return `RelayProfile.direct`; everything after that is the code of a real relay, the line of questions
and Try again included.

* **The relay in use before is remembered.** Off goes back to it. Choosing a relay, pairing with one or signing in to one
  switches the mode off.
* **The provider, the key and the model** are chosen right under the switch, and shared with Relay mode on the same device
  (`ModelSettings`: the key in the Keychain, the rest in `UserDefaults`). They are read before each request, so a change
  counts from the next question. Claude without a key fails at once with a sentence that says so, and makes no call.
* **Nothing is stored**: no photo, no history file. History shows the session in progress, from memory. Search and the
  practice page need the Mac relay, and the subject of a session is not used, as with an iPad relay.
* **What a relay would have done:** a question whose connection breaks, or whose app iOS suspends, is not finished by
  somebody else. The card fails and **Try again** asks the model once more, which the provider may bill a second time.
  The two automatic retries of the app cover the way to a relay, so they have nothing to do here.
* **Time:** the way inside the app is in the table of §4.6. What is left is the upload from the phone to the provider, about
  400 KB in base64 for one photo: well under a second on Wi-Fi or a good mobile connection, several seconds on a weak one.
  **Not measured against a real provider.**

### 3.6 The look: the exam sheet

The app and the practice page share one look. Two things matter on screen, the answer and whether it came in time;
everything else is quiet. A question is printed like an exam on French school paper: its text and its choices in the
system serif, and one thin red margin line on the left, with what the teacher adds in the margin (the mark, the number or
the kind of the question, on the page also the clock and the verdict). Nothing else uses that line.

| Name | Light | Dark | Used for |
|---|---|---|---|
| `paper` | `#F4F6FB` | `#10131C` | the page behind everything (in the app: answer mode only) |
| `sheet` | `#FFFFFF` | `#1A1F2C` | cards, panels, fields |
| `ink`, `soft` | `#1A2038`, `#5A6280` | `#E8EBF5`, `#A1A9C2` | text, secondary text |
| `rule` | `#D5DBEC` | `#30374B` | borders, the empty part of a bar |
| `pen` | `#2747C7` | `#93A8FF` | what can be tapped, what is selected |
| `margin` | `#CF3348` | `#FF8291` | the margin line; wrong, late, failed |
| `right` | `#17784A` | `#55CC90` | correct, in time |
| `warn` | `#8F5B00` | `#E9B95C` | to be checked |

They live in `ios/AskRelay/Views/Shared/Theme.swift` and at the top of `relay-py/app/web/index.html`, under the same names:
change both. Every colour of words is at least 4.5:1 on what it stands on, light and dark (`ThemeTests`). Corners: 6 for
marks, 10 for controls, 16 for sheets. Distances: 4, 8, 12, 16, 24. No shadow, no gradient, no web font. The answer is in the
rounded heavy system face. Under it the **deadline bar** shows how much of the limit the answer used: `right` in time,
`margin` and full when late. Forms and lists of the app keep the system's rows: a row of our own colour loses the highlight
that answers a tap.

---

## 4. Relay (on the Mac: Rust in front, FastAPI behind)

Two processes share the database, the photo store and `shared/`. **`relay-rs`** listens on port
8000 and answers `/healthz`, `/v1/warm`, sessions (create, read, end) and asks, for the `fake` and
`anthropic` providers. Everything else it passes on, as a stream, to the **Python relay** on
`127.0.0.1:8001`: accounts and sign-in (§6.5), practice, search, history, photos and the web page. With `ASKS_VIA=python`, or
with an OpenAI-compatible provider, it passes every request on and the Python relay answers the
asks too. §4.3 and §4.4 describe the ask path of both relays, and say where they differ.

### 4.1 Stack

| Item | Choice |
|---|---|
| Runtime | Python 3.12+, managed with `uv`. `relay-py/.python-version` pins 3.12: on 3.15 `uv sync` fails, because `onnxruntime` (under `fastembed`) has no wheel for it yet. Which 3.12 is the user's choice: `uv sync --python <path>`, once. |
| Web | FastAPI + uvicorn (uvloop, httptools), **one worker** (in-flight asks live in memory), fully async |
| DB driver | psycopg 3 (async) + `psycopg_pool`, raw SQL, no ORM. `pgvector` adapter. |
| Object store | `boto3` against RustFS (any S3-compatible server), called through `asyncio.to_thread` |
| LLM | `anthropic` SDK (`AsyncAnthropic`) for Claude, `openai` SDK (`AsyncOpenAI`) for OpenAI-compatible providers |
| Embeddings | `fastembed`, run in a thread |
| Misc | `python-multipart` (uploads), `qrcode` (pairing, invite and sign-in codes), `python-dotenv`, `cryptography` (passkey signatures, the ID tokens of Apple and Google) with `certifi`. Passwords are hashed with `hashlib.scrypt` from the standard library. |
| Config | `app/config.py` reads the environment once |
| Front door | `relay-rs`: Rust, axum + tokio on every core, sqlx for Postgres, reqwest (rustls) for Claude, the photo store and the Python relay. No SDK: the S3 upload is signed by hand. JSON objects keep the order they are written in (`serde_json` with `preserve_order`), which the answer schema needs. |

### 4.2 Configuration (`.env.example`)

```bash
# --- required
RELAY_SECRET=                    # openssl rand -hex 32 ; signs user tokens. The relay refuses to start without it.
DATABASE_URL=postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay
S3_ENDPOINT=http://127.0.0.1:9000
S3_ACCESS_KEY=askrelay
S3_SECRET_KEY=askrelay-secret
S3_BUCKET=askrelay

# --- LLM
LLM_PROVIDER=anthropic           # anthropic | openai | openrouter | xai | agent | fake
ANTHROPIC_API_KEY=
LLM_API_KEY=                     # key for openai / openrouter / xai / agent
LLM_BASE_URL=                    # overrides the provider's default URL (agent default: http://127.0.0.1:8642/v1)
LLM_MODEL=                       # one model for every deadline. Required for openai / openrouter / xai.
PROFILE_5=                       # per-deadline override: model@effort[+fast]
PROFILE_10=                      #   anthropic defaults: claude-haiku-5-5@off, claude-opus-5-5@low,
PROFILE_30=                      #   claude-opus-5-5@medium, claude-opus-5-5@high
PROFILE_60=
LLM_STRUCTURED=                  # schema | prompt. Default: schema, and prompt for agent.
LLM_WARM=connection              # off | connection (free) | schema (one tiny billed request that compiles the schema)
REPLY_LANGUAGE=                  # empty = language of the question
FAKE_TTFA_S=                     # LLM_PROVIDER=fake only: seconds until the answers (default 0.06)
FAKE_REVIEW_S=                   #   and from the answers to the review (default 0.06)

# --- two relays: Rust in front on port 8000, Python behind it (docs/BUILD_PLAN_RUST.md)
ASKS_VIA=rust                    # rust | python. python = the way back: the Rust relay passes every request on.
PYTHON_RELAY_URL=http://127.0.0.1:8001   # where the Rust relay finds the Python relay
EMBED_EVERY_S=30                 # how often the Python relay embeds the questions the Rust relay stored

# --- behaviour
RESPONSE_WAIT_MAX_SECONDS=10     # default deadline when the phone sends none: 5 | 10 | 30 | 60
REVIEW_GRACE_SECONDS=30          # the model call is cancelled at deadline + grace
MAX_IMAGES_PER_ASK=4
MAX_IMAGE_BYTES=8000000
EMBED_MODEL=sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2   # 384-d, French + English
PRACTICE_SCOPE=own               # own | all (train on everyone's questions)
RETENTION_DAYS=30
RELAY_NAME=                      # shown in the app. Default: this Mac's name.
PUBLIC_URL=                      # the address phones are sent to: written into every QR code and link for a phone
                                 #   (app.pair, app.account, "Connect an iPhone"). Default: http://<LocalHostName>.local:8000
                                 # Also the one address, besides http://localhost on the Mac, where passkeys are accepted.
                                 #   For that it must be https: tailscale serve --bg 8000, then
                                 #   PUBLIC_URL=https://<mac>.<tailnet>.ts.net (docs/2026-12-10/connect_and_sign_in.html, section 8).
                                 # Only the Python relay and its commands read it: restart the Python relay after a change.

# --- accounts. Email + password always works. The relay itself never sends an email.
SIGN_UP=open                     # open: anyone who reaches the relay may make an account, and every question costs you a model call.
                                 # invite: only with a code, (cd relay-py && uv run python -m app.account invite).
# Google, Apple and a confirmed email for everyone, on the relay's page: a Supabase project.
#     Step by step: docs/2026-12-13/sign_in_and_supabase.html.
SUPABASE_AUTH_URL=               # https://<project>.supabase.co/auth/v1. Empty = off.
SUPABASE_KEY=                    # the project's publishable key (sb_publishable_...): everyone can read it. Never a secret key.
# Without a project: the app's own buttons. It shows one only when its line is filled in (guide, section 9).
GOOGLE_CLIENT_ID=                # the iOS OAuth client id (<digits>-<letters>.apps.googleusercontent.com). Empty = Google sign-in off.
APPLE_BUNDLE_ID=                 # the app's bundle id, the audience of Apple identity tokens. Empty = Apple sign-in off.
# GOOGLE_JWKS_URL=               # tests only: where the signing keys of Google are fetched. Default: Google's own https URL.
# APPLE_JWKS_URL=                # tests only: the same for Apple. Whoever answers there decides which sign-ins are genuine.
```

**Accounts.** Nothing is required: with nothing set, a relay offers email + password and passkeys, and anyone who reaches it
may make an account. `SIGN_UP=invite` asks every new account for a code of `app.account invite`; any word but the two stops the
relay at startup, so that a typing mistake does not open it. `GOOGLE_CLIENT_ID` must look like `<digits>-<letters and digits>.apps.googleusercontent.com`
and the two `*_JWKS_URL` must be `https://` (or this machine): `config.check()` refuses anything
else at startup. The same for `SUPABASE_AUTH_URL`, which must end in `/auth/v1`, and for a `SUPABASE_KEY`
that is not a publishable key: route 1 tells it to everyone. `PUBLIC_URL` now has two jobs. It is the address written into every link and QR
code for a phone (`app.pair`, `app.account`, route 19). And it is the one origin, besides
`http://localhost`, where the passkey routes answer. Only the Python relay reads it. The relay never
derives an address from the request: behind the Rust relay every request comes from `127.0.0.1`.

### 4.3 Ask handling (the critical path)

`POST /v1/sessions/{id}/asks`. Steps 1–4 are everything that happens before the model call.

1. **Auth, no I/O:** split the bearer token into `user_id.signature`, recompute the HMAC with
   `RELAY_SECRET`, compare in constant time. The user row (name, `token_version`, revoked) comes
   from a 30-second in-memory cache.
2. **Validate in memory:** `deadline_s` is one of 5 / 10 / 30 / 60 (422 otherwise, on all three relays: `nan`, `inf`,
   `1e400`, `10.7` and an empty field too; not sent: the relay's default), 1 to
   `MAX_IMAGES_PER_ASK` files (422), each at most `MAX_IMAGE_BYTES` (413), each starting with the
   JPEG magic bytes `FF D8 FF` (415).
3. **Join or create the flight:** `flights.running(key)`, then `INFLIGHT[key] = Flight(user.id)`, with no `await`
   in between. A second request with the same key from the same user gets the same flight and replays its events; from
   another user it gets 409. One that comes before step 4 has told whose key it is waits for that.
4. **One DB round trip:** the session belongs to this user and is open (404 / 409 otherwise), and
   no settled ask exists for this key. A settled one (`answered`, `late`, `refused`) is replayed as events with no LLM
   call, even after its session has ended. One that `failed`, or that is `pending` with nobody running it, is run again
   under the same id: its row goes back to `pending` and takes session, deadline, note and the rest from the new request.
   Another user's key is 409.
   **In the Rust relay steps 3 and 4 are one lookup in memory, with no round trip:** it is the
   only writer of asks and loaded every key and session at startup (D16).
5. **Start the model stream** with the profile of the deadline (§4.4). **Beside it**, as a
   separate task: insert the `asks` row (`pending`).
6. **`answer` event** the moment the `answers` array is complete in the stream. If the deadline
   passes first, a `timeout` event is sent, and the answer is marked `late` when it arrives.
   **Then the photo upload starts.** It is awaited before `done`, for 3000 ms at most, all pages together. The pages
   stored by then are kept, the status does not change, and `done` says `photos_stored: false`. The same request again
   stores the missing pages, after the answer and the review of its replay and before its `done`. Started beside the
   model call, the upload competed with the asks arriving in the same burst (§4.6).
7. **`review` event** when the stream ends: question text, choices, explanation, key errors.
8. **Store in one transaction:** `llm_calls` (always, also for errors), `questions`,
   `asks.status / ttfa_ms / total_ms`. Then the key is settled (after a failure: free for the next run), and only then
   the `done` event goes out: a phone may send its next request the instant it reads that.
9. **Background:** the Python relay embeds the new `question_text` values: at once for an ask it
   answered itself, within `EMBED_EVERY_S` (30 s) for an ask the Rust relay stored.

The call is cancelled at `deadline_s + REVIEW_GRACE_SECONDS`. A phone that disconnects doesn't
cancel the ask: it finishes and is stored, and a retry replays it, or runs it again if it failed.

```python
INFLIGHT: dict[UUID, Flight] = {}
# ponytail: in-memory in-flight map, so one uvicorn worker only. Move to a pending-row lock
# (SELECT ... FOR UPDATE SKIP LOCKED) plus LISTEN/NOTIFY if the relay ever runs several workers.
```

**Concurrency:** every ask is its own asyncio task with its own DB transaction. Users don't
block each other. The pool holds up to 10 connections. S3 and embedding calls run in threads, the
photo uploads in 16 of their own: boto3 cannot be interrupted, so a photo store that hangs must not take the shared ones.
In the Rust relay every ask is a tokio task, and the runtime uses every core.

### 4.4 LLM layer (`relay-py/app/llm/`, `relay-rs/src/llm/`)

`stream_answer(images, profile, note, subject)` is an async generator. It yields the `answers`
array once, as soon as it is complete, then one final result (parsed JSON, usage, served model, status).

**System prompt** (`shared/system_prompt.txt`):

```text
You answer quiz questions from a photo, the way a contestant with a buzzer would: fast and exact.
The photo shows one or more questions, on paper or on another screen. Each is either a
multiple-choice question or a blank to fill in. The language is usually French or English.

Reply with JSON only, in this order:
1. "answers": one entry per question, in reading order. Write this first.
   - answer: for multiple choice, the label of the correct choice exactly as printed (A, B, C, D
     or 1, 2, 3, 4). For a blank, the word or short phrase that fills it.
   - confidence: 0 to 1.
2. "reviews": one entry per question, same order.
   - kind: "mcq" or "blank".
   - lang: "fr", "en" or "other".
   - question_text: the question transcribed faithfully, without the choices.
   - choices: every choice with its label and text. For each wrong choice, key_error is one short
     phrase naming the key error. For the correct choice, key_error is "". Empty list for a blank.
   - answer_text: the answer in words (the text of the correct choice, or the filled-in words).
   - accepted: other spellings or forms that are also correct for a blank. Empty list for mcq.
   - explanation: why the answer is right, in at most two short sentences.
3. "issues": problems with the photo (blur, glare, cut-off text). Empty list if none.

If no question is legible, return empty "answers" and "reviews" and describe the problem in "issues".
Write in the language of the question. Write math as plain text (x^2, sqrt(x), 3/4), never LaTeX.
```

The relay appends `Answer in <REPLY_LANGUAGE>.` and `Subject: <subject>.` when they are set.

**Output schema** (`shared/answer_schema.json`): `answers[] {answer, confidence}`,
`reviews[] {kind, lang, question_text, choices[] {label, text, key_error}, answer_text, accepted[], explanation}`,
`issues[]`. Everything is required and `additionalProperties` is false. The relay clamps
`confidence` to [0, 1] and pairs `answers[i]` with `reviews[i]`.

**Answers first.** The scanner looks for the `"answers"` key in the growing text and returns the
array once its closing bracket arrives, which is a few dozen tokens into the reply. It doesn't
depend on key order: if a model wrote `reviews` first, the answer would simply arrive later.

**Deadline profiles** (D12). A profile is `model@effort[+fast]`. `effort` is `off` (thinking
disabled, only on models that allow it), `low`, `medium`, `high`, `xhigh` or `max`. `+fast` adds
Claude's fast mode. Resolution order: `PROFILE_<deadline>`, then `LLM_MODEL` with the tier's
effort, then the provider defaults below.

| Deadline | Default profile (anthropic) | Reason |
|---|---|---|
| 5 s | `claude-haiku-5-5@off` | Opus 5.5 always thinks before it answers. Haiku 5.5 with thinking off is the fastest Claude option. |
| 10 s (default) | `claude-opus-5-5@low` | the default model, shallow thinking |
| 30 s | `claude-opus-5-5@medium` | |
| 60 s | `claude-opus-5-5@high` | |

For other providers set `LLM_MODEL` (one model for all deadlines) or the four `PROFILE_*` values.
An effort is only sent to an OpenAI-compatible provider when the profile names one, because many
models reject `reasoning_effort`.

**Backend `anthropic`:**

```python
kwargs = dict(
    model=profile.model, max_tokens=16000, system=SYSTEM_PROMPT,
    messages=[{"role": "user", "content": content}],          # "Page n" + base64 JPEG blocks, then the note
    output_config={"effort": effort, "format": {"type": "json_schema", "schema": ANSWER_SCHEMA}},
)
if profile.effort == "off":                 # Haiku 5.5 accepts this at low/medium/high effort
    kwargs["thinking"] = {"type": "disabled"}
if profile.fast:
    kwargs["speed"] = "fast"
if supports_fallbacks(profile.model):       # Opus 5.x, Sonnet 5.5, Fable. Never Haiku 5.5.
    kwargs["betas"] = ["server-side-fallback-2026-07-01"]
    kwargs["fallbacks"] = "default"

async with client.beta.messages.stream(**kwargs) as stream:
    async for text in stream.text_stream:
        ...                                  # scanner → yield the answers
    message = await stream.get_final_message()
```

Rules for current Claude models (they return 400 otherwise):
* Never send `temperature`, `top_p` or `top_k`. No assistant prefill. No `budget_tokens`.
* Opus 5.5 can't disable thinking: lower `effort`. Haiku 5.5 may send `thinking: {"type": "disabled"}`.
* Don't send `fallbacks` to Haiku 5.5: it has no server-side fallback.
* Check `stop_reason` before reading content: `refusal` → ask status `refused`, `max_tokens` → `failed`.
  Store `message.model`, which changes after a fallback.
* Exact model IDs, no date suffixes. Typed SDK errors (`RateLimitError`, `APIStatusError`,
  `APITimeoutError`, `APIConnectionError`), never string matching.
* `LLM_STRUCTURED=prompt` drops `output_config.format` and relies on the prompt. The first request
  with a new schema pays a one-time compile wait, which `LLM_WARM=schema` moves to startup.

**The same backend in Rust** (`relay-rs/src/llm/claude.rs`). There is no official Rust SDK, so the relay
posts to `/v1/messages` itself over `reqwest`: the same body, field for field, plus `x-api-key`,
`anthropic-version: 2026-10-21` (what SDK 2.10 sends) and the fallback beta header. A test runs
both relays against a stand-in provider and compares the two requests. The stream is read by a
small state machine, fed one event at a time: text deltas go to the scanner, thinking deltas are
never read, `message_start` or a `fallback` block names the model that served, `message_delta`
carries the stop reason and the usage. What differs from the SDK path: one attempt per ask (no
retry on 429 or 5xx), errors told apart by HTTP status and `error.type`, and the key read from
`ANTHROPIC_API_KEY` only. With `LLM_WARM=schema` the one billed warm-up request is still the
Python relay's: the Rust relay only opens its connection, which is free.

**Backend OpenAI-compatible** (`openai`, `openrouter`, `xai`, `agent`): chat completions with
`stream=True`, images as `image_url` data URIs, and `response_format` JSON schema in `schema` mode.

| `LLM_PROVIDER` | Default base URL | Structured mode | Notes |
|---|---|---|---|
| `openai` | `https://api.openai.com/v1` | schema | set `LLM_MODEL` |
| `openrouter` | `https://openrouter.ai/api/v1` | schema | slugs like `anthropic/claude-haiku-5.5`; pick models that support structured outputs |
| `xai` | `https://api.x.ai/v1` | schema | Grok vision models; set `LLM_MODEL` |
| `agent` | `http://127.0.0.1:8642/v1` | prompt | a running agent session on a local port. Hermes: set `API_SERVER_ENABLED=true` and `API_SERVER_KEY` in `~/.hermes/.env`, restart `hermes gateway`, and put the key in `LLM_API_KEY`. Default model name `hermes-agent`. An agent may use its tools, so prefer the 30 s or 60 s deadline. |

In `prompt` mode the relay takes the JSON from the first `{` to the last `}` of the reply, so
code fences or a sentence around it do no harm.

**Backend `fake`:** canned multiple-choice answers after a configurable delay (`FAKE_TTFA_S`,
`FAKE_REVIEW_S`). A `note` such as `fake:ttfa=0.4,review=0.1` sets the delay for one ask, and `fake:fail` makes the model fail (the demo model of the iPad relay takes no note): it is how
a black-box test gets a slow model. Used by tests and for UI work without spending money.

**Warm-up (`POST /v1/warm`):** at most once every 20 s, the relay opens or refreshes the
connection to the provider with a free request (list models). Keep-alive is raised from the HTTP
client's 5-second default to 120 s, so an ask rarely pays a TLS handshake. The Rust relay does
the same for its own connection, and reads the user row again, so the next ask waits for no lookup.

### 4.5 Model choice and cost

One 1568 px photo is about 2–2.5k input tokens, plus about 700 tokens of prompt and schema.
The reply is about 300–450 tokens, plus thinking.

| Profile | Price in / out per 1M tokens | Est. cost per ask | Use |
|---|---|---|---|
| `claude-haiku-5-5@off` | $0.10 / $0.50 | ≈ $0.0005 | 5 s deadline |
| `claude-opus-5-5@low` | $4 / $20 | ≈ $0.03 | 10 s deadline (default) |
| `claude-opus-5-5@medium` | $4 / $20 | ≈ $0.05 | 30 s deadline |
| `claude-opus-5-5@high` | $4 / $20 | ≈ $0.11 | 60 s deadline |
| `+fast` on Opus 5.5 | $8 / $40 | about 2× | faster output, thinking included; try it if the 10 s tier is slow |

These are estimates. `llm_calls` records tokens and cost for every call: re-baseline from it.
Which model answers each tier is your decision: change `PROFILE_*`.

### 4.6 Latency budget per ask

| Step | Target | Where it is measured |
|---|---|---|
| Frame → JPEG on the phone | < 50 ms | `asks.client_prep_ms` |
| Upload of about 300 KB over LAN | < 100 ms | phone total − relay total |
| Relay before the model call (auth, validation; one DB round trip in the Python relay only) | < 10 ms | `asks.pre_model_us`, `asks.overhead_ms` |
| Model: first token to the end of `answers` | the only large term | `llm_calls.ttfa_ms` |
| Relay → phone → screen | < 30 ms | phone |
| **Goal** | **Everything except the model under 200 ms. Answer inside the chosen deadline.** | answer card, `session_summary` |

**Measured on 2026-11-19** (fake model that answers in 60 ms, iPhone simulator on this Mac):

| Step | Measured |
|---|---|
| Phone: tap → request sent (`client_prep_ms`), steady state | 28 ms |
| Relay before the model call (`overhead_ms`) | 1–10 ms |
| Relay: request in → answer event (`ttfa_ms`), of which 60 ms is the fake model | 63–72 ms |
| Phone: tap → answer on screen | about 100–130 ms |
| iPad relay (simulator): request in → answer event | 66–67 ms, overhead 1 ms |

**Direct mode on 2026-12-15** (the app's own code in an optimised build on this Mac, one 300 KB photo, 40 asks, without the
Keychain): tap → model call starts 0.5 ms at the median, 4.0 ms at p95; building the provider's request 1.3 ms and 3.8 ms.
Four pages: 1.6 and 7.5 ms at the median. In the simulator (debug build, a stand-in provider on the Mac) a card showed
"everything else 12 ms". The way from a phone to a real provider is not in any of these numbers.

**Measured on 2026-12-07 under a burst** (fake model, 30 phones each sending a 300 KB photo at the
same instant, `relay-rs/src/bin/burst/`, median of three runs). The span is `asks.pre_model_us`:
request headers in → model call starts. `overhead_ms` starts later, once the upload is parsed,
and misses that part.

| Relay | p50 | p95 | p99 |
|---|---|---|---|
| Python as it was (photo upload beside the model call) | 19.5 ms | 32.1 ms | 74.3 ms |
| Python now (photo upload after the answer) | 12.1 ms | 21.3 ms | 25.1 ms |
| Rust relay (check from memory, upload after the answer; nine runs) | 2.3 ms | 7.9 ms | 10.5 ms |
| The same once in service, with the Claude client and the proxy built in (nine more runs) | 2.5 ms | 8.6 ms | 10.4 ms |
| One phone at a time: Python / Rust | 5.4 / 0.7 ms | 16.8 / 0.8 ms | 19.6 / 4.1 ms |

The 10 ms line holds for one ask at a time in Python at the median only, and for a burst in the
Rust relay at p95. The database round trip costs 0.33 ms back to back and 4.98 ms after one
second of idle: that is why a benchmark loop never showed it.

**Where that time goes** (`relay-rs/src/timing.rs`, 2026-12-13). Each ask of the Rust relay carries a
stopwatch with eight stages and prints them in its log line, in microseconds:
`stages=body:249,auth:14,form:32,decide:17,start:57,answer:63034,review:62179,store:8172`. The first
five add up to `pre_model_us`. `burst --relay rust` prints the percentiles of each stage. The stages
are not stored and not on the wire, and the Python relay has none.

| Before the model call, ms | `body` (the upload) | `auth` | `form` | `decide` | `start` |
|---|---|---|---|---|---|
| One phone, p50 / p95 | 0.18 / 0.52 | 0.016 / 0.046 | 0.036 / 0.10 | 0.024 / 0.12 | 0.070 / 0.24 |
| 30 phones, p50 / p95 | 2.6 / 11.2 | 0.005 / 0.083 | 0.028 / 0.17 | 0.005 / 0.22 | 0.030 / 0.24 |

Taken while another job kept the Mac busy: the p95 values are an upper bound, measure again on a quiet
Mac. Run in turn under that load, the relay with and without the stopwatch gave the same p50 and p95
(3.0 / 9.4 ms with, 3.4 / 9.7 ms without, median of eight runs each); p99 was too scattered to compare.
What `pre_model_us` does not see: encoding the photo for Claude comes after it, inside `answer`, and
took 0.63 ms for 300 KB in a one-off benchmark.

So everything except the model costs roughly 50–70 ms here. The simulator has no camera, so the
frame-grab path and a real Wi-Fi hop are **not measured**: check them on a device. Real model
times are **not measured** either: they need an API key and a billed run, and they decide whether
each tier's default profile holds its deadline.

---

## 5. Data architecture

### 5.1 Stores

| Data | Store | Format | Retention |
|---|---|---|---|
| Users, sessions, asks, answers, practice attempts, LLM call metrics | PostgreSQL 17 | relational tables, JSONB for choices | `RETENTION_DAYS` (30) |
| Accounts: email, display name, password hash (scrypt), Apple / Google identities, passkey public keys | PostgreSQL 17 | columns of `users`, tables `identities`, `passkeys` | until the account is deleted |
| One-time codes (invite, reset, app) | PostgreSQL 17 | `auth_codes`, SHA-256 of the code only | `app.purge` deletes them a day after they expire |
| Question embeddings | PostgreSQL + pgvector | `vector(384)`, HNSW cosine index | same |
| Question photos | RustFS (S3 API), bucket `askrelay` | `sessions/{session_id}/{ask_id}-{page}.jpg`, ≤ 2048 px | same, deleted with the session |
| Signing secret | relay `.env` | string | until rotated |
| Relay tokens | phone Keychain; the browser's `localStorage` for the page | string | until the token version moves: a new password, a reset, sign out everywhere, `disable`, `--revoke` |
| Passkey private keys | the user's device or iCloud Keychain, never the relay | | until removed there |

**Only required data:** no raw provider responses, no thinking text, no device identifiers beyond
a label. An `llm_calls` row keeps the provider's reply only when it could not be parsed.

MinIO, the usual choice for a local S3 store, no longer publishes container images (the pull fails
as of 2026-11), so the compose file uses RustFS. The relay only uses the S3 API (`S3_ENDPOINT`), so
SeaweedFS, Garage or real S3 can replace it with a compose change. The compose file uses the
`latest` tag: pin a version once you settle on one.

### 5.2 Entity relationships

```mermaid
erDiagram
  users ||--o{ sessions : "opens"
  sessions ||--o{ asks : "has"
  asks ||--o{ llm_calls : "attempted by"
  asks ||--o{ questions : "yields"
  users ||--o{ questions : "owns"
  questions ||--o{ attempts : "practised in"
  users ||--o{ attempts : "makes"

  users ||--o{ identities : "signs in as"
  users ||--o{ passkeys : "holds"
  users ||--o{ auth_codes : "app codes"

  users {
    uuid id PK
    text name UK "acct-<8 hex> for an account"
    int token_version
    timestamptz revoked_at
    text email UK "lower case, null without an account"
    text display_name
    text password_hash "scrypt, null without a password"
  }
  identities {
    text provider PK "apple | google | supabase"
    text subject PK
    uuid user_id FK
  }
  passkeys {
    text credential_id PK
    uuid user_id FK
    text rp_id
    bytea public_key
    int alg "-7 ES256 | -257 RS256"
    bigint sign_count
    text name
    timestamptz last_used_at
  }
  auth_codes {
    text code_hash PK
    text kind "invite | reset | app"
    text email
    uuid user_id FK
    text challenge "PKCE S256, app codes only"
    timestamptz expires_at
    timestamptz used_at
  }
  sessions {
    uuid id PK
    uuid user_id FK
    text device_label
    text subject
    timestamptz started_at
    timestamptz ended_at
  }
  asks {
    uuid id PK
    uuid session_id FK
    uuid client_id UK "Idempotency-Key"
    int deadline_s
    jsonb images "S3 keys"
    text status "pending|answered|late|refused|failed"
    int client_prep_ms
    int overhead_ms
    int pre_model_us
    int ttfa_ms
    int total_ms
  }
  llm_calls {
    uuid id PK
    uuid ask_id FK
    text provider
    text model
    text effort
    text status "ok|refused|error|timeout"
    int ttfa_ms
    int latency_ms
    int input_tokens
    int output_tokens
    numeric cost_usd
  }
  questions {
    uuid id PK
    uuid ask_id FK
    uuid user_id FK
    text kind "mcq|blank"
    text lang "fr|en|other"
    text question_text
    jsonb choices
    text answer
    text answer_text
    jsonb accepted
    text explanation
    real confidence
    vector embedding "384-d"
  }
  attempts {
    uuid id PK
    uuid user_id FK
    uuid question_id FK
    text given
    bool correct
    int elapsed_ms
    int deadline_s
  }
```

### 5.3 Schema

The schema is `relay-py/migrations/001_init.sql`, `002_pre_model.sql`, `003_accounts.sql` and `004_supabase.sql`
(one more `identities.provider`). Points worth knowing:

* `asks.client_id` is unique: it is the idempotency key. A failed ask keeps its row (status, reason) until the next run
  of its key takes the row over; `llm_calls` keeps one row per attempt.
* `asks.images` lists the stored pages only: fewer than the ask had photos when the photo store failed.
* `asks.pre_model_us` (`002_pre_model.sql`): request headers in → model call starts, in
  microseconds. `overhead_ms` starts at the handler, after the upload is parsed.
* `questions.user_id` and `questions.session_id` are denormalised so search and practice filter
  without joins.
* `questions.choices` is `[{label, text, key_error}]`. `questions.answer` is the choice label for
  `mcq` and the filling text for `blank`.
* `questions.embedding vector(384)` has an HNSW cosine index and is filled in the background.
* **Accounts** (`003_accounts.sql`, applied on 2026-12-10). It only adds: three nullable columns on
  `users` (`email`, unique where not null and stored lower-cased; `display_name`; `password_hash`)
  and three tables, `identities`, `passkeys`, `auth_codes`. A user made by `app.pair` keeps
  working unchanged: no email, no way to sign in, only its token. An account's `users.name` is
  `acct-<first 8 hex of its id>`: that, never the email, is what the relays log.
* `auth_codes.code_hash` is the SHA-256 of the code: the code itself exists only where it was
  printed or shown. One statement consumes a code (`used_at is null and expires_at > now()`), so
  two requests at once cannot both use it.
* `passkeys.sign_count` is advanced by the statement that records a sign-in, so the same assertion
  arriving twice signs in once.
* The view `session_summary` gives, per session: asks, questions, answers inside the deadline,
  p50 time-to-answer, p50 overhead, cost.
* **Migrations:** at startup the relay applies `migrations/*.sql` in filename order and records
  each file in `schema_migrations`. Applied files are never edited: changes go into a new `00N_*.sql`.
* **Embedding model:** changing `EMBED_MODEL` to another 384-d model needs only
  `UPDATE questions SET embedding = NULL` (the startup backfill re-embeds). Another dimension
  needs a migration.

### 5.4 Useful queries

```sql
-- Session overview: did answers land inside the deadline, and how much was overhead?
select * from session_summary order by started_at desc limit 20;

-- Time to answer by deadline and model
select a.deadline_s, c.model, c.effort, count(*) as asks,
       percentile_cont(0.5) within group (order by a.ttfa_ms) as p50_ttfa_ms,
       percentile_cont(0.95) within group (order by a.ttfa_ms) as p95_ttfa_ms,
       avg((a.status = 'answered')::int)::numeric(4,2) as inside_deadline,
       avg(c.cost_usd) as avg_cost
from asks a join llm_calls c on c.ask_id = a.id
group by 1, 2, 3 order by 1, 2;

-- Semantic search (what GET /v1/search runs); $1 = embedding of the query, $2 = user
select question_text, answer, answer_text, 1 - (embedding <=> $1) as similarity
from questions where user_id = $2 and embedding is not null
order by embedding <=> $1 limit 5;

-- Practice accuracy per language
select q.lang, count(*) as attempts, avg(t.correct::int)::numeric(4,2) as accuracy
from attempts t join questions q on q.id = t.question_id group by 1;
```

### 5.5 Retention and deletion

`uv run python -m app.purge` deletes sessions whose `started_at` is older than `RETENTION_DAYS`
(rows cascade) and removes their photos from S3, then deletes the one-time codes that expired more
than a day ago. `--session <uuid>` deletes one session right away.

**Deleting an account** (`POST /v1/me/delete`, the app's Settings) deletes the user row first, so
its token and every session, ask, question, attempt, identity, passkey and code go with it, then
the photos of its sessions, and once more 150 s later: the Rust relay can still accept that
token for 30 s, and an ask accepted then uploads its photo as late as 94 s after it started (60 s + 30 s for the
model, then the limit of the photo store).
`ponytail:` a relay restarted inside those 150 s can leave such photos behind (`app/routes/accounts/me.py`).

---

## 6. Connectors and API contract

### 6.1 Connector matrix

| # | From → to | Protocol | Auth | Payload | Timeout / retry | On failure |
|---|---|---|---|---|---|---|
| C1 | App → relay | HTTP/1.1. LAN: `http://<host>.local:8000` (Mac) or `http://<address>:8010` (iPad). Remote or shared Wi-Fi: HTTPS through Tailscale. | `Authorization: Bearer <user token>` | JSON; `multipart/form-data` up; SSE down for asks | request timeout = deadline + grace + 10 s; 3 attempts with the same `Idempotency-Key` on network errors | Retry banner. The result can be recovered through `GET /v1/sessions/{id}`. |
| C2 | Relay → Anthropic | HTTPS, Messages API streaming: `reqwest` in the Rust relay, the `anthropic` SDK in the Python relay | `ANTHROPIC_API_KEY` (relay only) | base64 JPEG blocks + text, `output_config` | connect 5 s; cancelled at deadline + grace; one attempt (Rust), SDK `max_retries=1` (Python) | `llm_calls` row, ask `failed`, shown on the card |
| C3 | Python relay → OpenAI-compatible (OpenAI, OpenRouter, xAI, local agent) | HTTPS or local HTTP, chat completions streaming through the `openai` SDK | `LLM_API_KEY` | `image_url` data URIs, optional `response_format` | same as C2 | same as C2 |
| C4 | Relay → Postgres | psycopg 3 async pool (Python) and sqlx pool (Rust), up to 10 connections each, `127.0.0.1:5432`. The Rust relay holds one more for its single-writer lock. | password in `DATABASE_URL` | SQL | `statement_timeout = 5s` | 500; an ask in flight still streams its answer and is reported `failed` if it can't be stored |
| C5 | Relay → S3 (RustFS) | S3 API over HTTP, `127.0.0.1:9000` | access key + secret | JPEG objects | starts once the answer is out, never before the model call; 3000 ms for all the photos of an ask, one attempt each | logged; the answer is still delivered, the ask is stored with the pages that made it, and `done` has `photos_stored: false`. The same request again stores the rest. |
| C6 | Python relay → embedder | in-process fastembed, in a thread | none | question text | background, best effort | embedding stays NULL, the next pass (every `EMBED_EVERY_S`) retries |
| C7 | Relay screen → Camera app → AskRelay | QR code → a link of the scheme `askrelay` (§6.5, "Links"): `askrelay://pair?…` carries a token; `askrelay://account?…` carries a one-time code, an invite or a reset code | in the link | relay URL, and the token or code | the app asks before it talks to a relay it does not know; a failed first contact is retried once after 2 s and once when the app comes back to the front | a new code from the page (2 minutes each), `app.pair` again, or reopen Relay mode on the iPad |
| C8 | Browser → relay | HTTP, same API as the app | the token a sign-in returns (email + password, passkey), or the one in the `#t=` fragment of the pairing URL; kept in `localStorage` | JSON | none | the page shows its sign-in card again |
| C10 | Python relay → Apple / Google | HTTPS GET of the provider's public key set (`APPLE_JWKS_URL`, `GOOGLE_JWKS_URL`), only when Apple or Google sign-in is configured | none | JWKS | kept in memory | `503 provider_unavailable`; email + password still works. **Never run against the real URLs.** |
| C12 | Python relay → Supabase project | `GET {SUPABASE_AUTH_URL}/user`, once per sign-in through Supabase, only when it is configured | the user's access token, the publishable key in `apikey` | the user, as JSON | 5 s without a byte | `503 provider_unavailable`; the other ways to sign in, and every token already given out, still work. **Run against the auth server itself (`supabase/gotrue` v2.199.0) on this Mac, never against a hosted project.** |
| C11 | App → Google | HTTPS in the system web sign-in sheet, then `POST https://oauth2.googleapis.com/token` (authorization code + PKCE, no client secret) | the iOS client id | only `id_token` is read | none | the sign-in ends with a sentence. **Never run.** |
| C9 | Rust relay → Python relay | HTTP/1.1, `127.0.0.1:8001`. Method, path, headers and body passed on unchanged, the reply streamed back as it arrives | the caller's own bearer token, checked by the Python relay | whatever the route carries | connect 5 s, then no limit: a proxied ask is a stream | `502 {"detail": "the Python relay does not answer at …"}`. The ask path does not depend on it. |

### 6.2 Endpoints

All endpoints except `/healthz`, `/` and the sign-in routes of §6.5 need the bearer token. Errors use
`{"detail": "..."}`; the account routes add a machine `code` (§6.5).
"Both" means the Mac relay and the relay inside the app implement it (an iPad in Relay mode, direct mode). On the Mac, `relay-rs` answers
`/healthz`, `/v1/warm`, `POST /v1/sessions`, `GET /v1/sessions/{id}`, `…/end` and `…/asks` itself.
The Python relay answers the others, through it, and all of §6.5.

| Method & path | Relay | Request | Success | Errors |
|---|---|---|---|---|
| `GET /healthz` | both | none | `200 {"ok": true, "name": "…", "kind": "mac"}` | none |
| `POST /v1/warm` | both | none | `204` | 401 |
| `POST /v1/sessions` | both | `{"device_label": "iPhone 17", "subject": "culture générale", "locale": "fr-FR"}` | `201 {"session_id", "provider", "deadlines": [5,10,30,60], "default_deadline_s": 10, "profiles": {"10": "claude-opus-5-5@low", …}}` | 401, 422 |
| `POST /v1/sessions/{id}/asks` | both | multipart: `images` (1–4 JPEG), `deadline_s`, `note` (optional: it takes the place of the model's user text "Answer the question(s) in the photo."; empty counts as none). Headers: `Idempotency-Key: <uuid>`, `X-Client-Prep-Ms` (optional) | `200 text/event-stream` (§6.3) | 401, 404, 409 (the session has ended, or the key belongs to another user's ask), 413, 415, 422 |
| `GET /v1/sessions/{id}` | both | none | `200 {"session": {...}, "asks": [AskResult...]}` | 401, 404 |
| `GET /v1/sessions` | Mac | none | `200 [session summaries]`, newest first, at most 50, **only sessions with at least one ask**: a session that was opened and never used is not history | 401 |
| `POST /v1/sessions/{id}/end` | both | none | `200 {"asks", "questions", "inside_deadline", "p50_ttfa_ms", "cost_usd"}` | 401, 404 |
| `GET /v1/questions` | Mac | none | `200 [Question + created_at]`, newest first (the history tab) | 401 |
| `GET /v1/search?q=…&k=5` | Mac | none | `200 [{"id", "question_text", "answer", "answer_text", "similarity", "created_at"}]` | 401, 422 |
| `GET /v1/practice/next?lang=fr\|en\|any&kind=mcq\|blank\|any` | Mac | none | `200 {"question": {"id", "kind", "lang", "question_text", "choices": [{"label", "text"}]}, "stats": {...}}`, or `"question": null` | 401 |
| `POST /v1/practice/attempts` | Mac | `{"attempt_id"?, "question_id", "given", "elapsed_ms", "deadline_s"}`. `attempt_id` is a UUID made by the page: sent twice, it stores one attempt | `200 {"correct", "answer", "answer_text", "explanation", "key_error", "stats": {...}}` | 401, 404 |
| `GET /v1/questions/{id}/image` | Mac | none | `200 image/jpeg`: the first page of the ask (`ponytail:` the route has no page parameter) | 401, 404 |
| `GET /` | Mac | none | the web page: sign-in, account, practice (§7) | none |

### 6.3 The ask stream

Each event is two lines, `event: <name>` and `data: <one line of JSON>`, then a blank line.

| Event | When | Data |
|---|---|---|
| `accepted` | the ask passed validation and the model call is starting | `{"ask_id", "deadline_s", "model"}` |
| `answer` | the model finished the `answers` array | `{"answers": [{"index": 1, "answer": "B", "confidence": 0.93}], "ttfa_ms": 2840, "late": false}` |
| `timeout` | the deadline passed with no answer yet | `{"deadline_s": 10}` |
| `review` | the model finished | `{"questions": [Question...], "issues": []}` |
| `done` | the result is stored (always the last event) | `AskResult` without `questions`, plus `photos_stored` (bool, Mac relays only): every photo of this request is in the photo store. Not stored in the database, and not in `GET /v1/sessions/{id}` |

```json
{
  "ask_id": "6f1c2a8e-…",
  "status": "answered",
  "deadline_s": 10,
  "ttfa_ms": 2840,
  "total_ms": 5120,
  "overhead_ms": 6,
  "model": "claude-opus-5-5",
  "created_at": "2026-11-19T15:04:05Z",
  "issues": [],
  "questions": [
    {
      "id": "0b9d…",
      "index": 1,
      "kind": "mcq",
      "lang": "fr",
      "question_text": "Quelle est la capitale de l'Australie ?",
      "choices": [
        {"label": "A", "text": "Sydney", "key_error": "plus grande ville, pas la capitale"},
        {"label": "B", "text": "Canberra", "key_error": ""},
        {"label": "C", "text": "Melbourne", "key_error": "ancienne capitale provisoire"},
        {"label": "D", "text": "Perth", "key_error": "capitale d'un État, pas du pays"}
      ],
      "answer": "B",
      "answer_text": "Canberra",
      "accepted": [],
      "explanation": "Canberra est la capitale fédérale depuis 1913.",
      "confidence": 0.93
    }
  ]
}
```

`status`: `answered` (answer inside the deadline), `late` (answer after it), `refused`, `failed`
(no answer by deadline + grace, a provider error, or no legible question; the reason is in `issues`). A settled ask
(`answered`, `late`, `refused`) sends the same events again from storage. A `failed` one is never replayed: the next
request with its key runs the model again under the same `ask_id`, and needs an open session.

### 6.4 Smoke test with curl

```bash
cd relay-py && uv run python -m app.pair --name me --print-token   # prints the token only
export R=http://localhost:8000 T=<token>
SID=$(curl -s -X POST $R/v1/sessions -H "Authorization: Bearer $T" \
      -H 'Content-Type: application/json' -d '{"device_label":"curl"}' | jq -r .session_id)
curl -N -X POST $R/v1/sessions/$SID/asks -H "Authorization: Bearer $T" \
     -H "Idempotency-Key: $(uuidgen)" -F deadline_s=10 -F images=@question.jpg
```

### 6.5 Accounts and sign-in (Mac relay)

Twenty routes, all answered by the Python relay (`relay-py/app/routes/accounts/`) and passed on unchanged
by the Rust front door. The iPad relay has none of them: the app reads a 401, 404 or 405 from
`GET /v1/auth/config` as "this relay has no accounts, pairing only".

**Rules for every route.**

* The body is one JSON object of at most 16 KiB (`413 too_large`). An empty body means `{}` and
  needs no `Content-Type`; a body that is not empty must be `application/json`
  (`415 unsupported_media_type`). Every field is a string, except `public_key_alg`, a whole number.
  A field marked `?` may be absent or `null`. Anything else is `422 invalid_request`.
* A refusal is `{"detail": "<one English sentence>", "code": "<code>"}`. The one exception is the
  token check, unchanged: `401 {"detail": "missing or invalid token"}`. A client also meets
  answers without `code` that these routes do not write: the front door's 502 while the Python
  relay is down, FastAPI's 404 and 405. So `code` is optional for a client.
* Every answer carries `Cache-Control: no-store`, but the token check's 401: it stays byte for byte what it always was,
  and carries nothing to keep.
* `429` is `too_many_attempts` (five failures in 15 minutes for one email or one user id;
  `Retry-After` is the seconds until the oldest of them leaves the window, at most 900) or `busy`
  (eight password hashes already wait; `Retry-After: 2`). While an email is locked out, the right
  password is refused too. A reset code is not: route 5 neither reads nor feeds the count, and a
  good reset clears it. Otherwise anyone who knows an address could keep its owner out for good.
* `Account` = `{"id", "name", "email" | null, "methods": ["password" | "passkey" | "apple" | "google" | "supabase"], "passkeys": [{"id", "name", "created_at", "last_used_at" | null}], "created_at"}`.
  A user made by `app.pair` has `email: null` and `methods: []`.
* `AuthResult` = `{"token", "account": Account, "created": bool}`. `token` is the relay's signed
  user token of §8, used as `Authorization: Bearer` everywhere. Tell a new account by `created`,
  never by the status.
* `403 account_disabled` is said only after the credentials verified, by every route that returns
  an `AuthResult`.

| # | Method & path | Token | Request | Success | Refusals, in the order they are checked |
|---|---|---|---|---|---|
| 1 | `GET /v1/auth/config` | no | none | `200 {"providers": ["email", "passkey", "apple"?, "google"?], "google_client_id": "…" \| null, "signup": "open" \| "invite"}` (`SIGN_UP`). With a Supabase project `"supabase"` is one more provider, and there are three more fields: `supabase_url` and `supabase_key`, with which the page signs in there, and `page_url` (`PUBLIC_URL`), the address of the page that the project can send people back to. | none |
| 2 | `POST /v1/auth/challenge` | no | none | `200 {"nonce", "expires_in": 600}`: the nonce of one Apple or Google sign-in. Nothing is stored. | none |
| 3 | `POST /v1/auth/email/login` | no | `{"email", "password"}` | `200 AuthResult` | 429 · `401 invalid_credentials` (one answer, and one hash, whether the account exists or not) · `403 account_disabled` |
| 4 | `POST /v1/auth/email/signup` | no | `{"email", "password", "name", "invite_code"?}` | `201 AuthResult`, `created: true` | `422 invalid_email` · `422 weak_password` (8 to 128 characters, not the email) · `422 invalid_name` (1 to 80 characters) · `403 invite_required` (a code is needed and none came) · `403 invite_invalid` (unknown, used, expired, or bound to another email) · `429 busy` · `409 email_in_use`. A signup that fails does not use up the invite. |
| 5 | `POST /v1/auth/email/reset` | no | `{"email", "code", "password"}` | `200 AuthResult`. The token version moves: every other token of the user is dead. The account's passkeys are deleted in the same transaction (they were let in by the password being replaced): `account.passkeys` is `[]`. | `422 weak_password` (before the code is looked at) · `403 code_invalid` (also for an address that is not an email; wrong codes are not counted) · `429 busy` (never `too_many_attempts`) · `403 account_disabled` |
| 6 | `POST /v1/auth/apple` | no | `{"identity_token", "nonce", "name"?, "invite_code"?}` | `200 AuthResult` (`created: true` for a new account) | `404 provider_disabled` · `401 invalid_token` · `401 nonce_invalid` · `503 provider_unavailable` · `409 email_in_use` (the verified email already has an account: nothing is linked by email) · `403 invite_required` · `403 invite_invalid` · `403 account_disabled` |
| 7 | `POST /v1/auth/google` | no | `{"id_token", "nonce", "invite_code"?}` | as route 6 | as route 6 |
| 8 | `POST /v1/auth/passkey/options` | no | none. Header `Origin`: where the page is open. | `200 {"challenge", "rp_id", "timeout_ms": 120000}` | `403 origin_not_allowed` |
| 9 | `POST /v1/auth/passkey/login` | no | `{"id", "client_data_json", "authenticator_data", "signature", "user_handle"?}`, base64url as the browser gives them | `200 AuthResult` | `401 passkey_invalid` (every failure, the reason is never told) · `403 account_disabled` |
| 10 | `POST /v1/auth/exchange` | no | `{"code", "verifier"?}` | `200 AuthResult`: the app trades a one-time code (route 19) for a token | `403 code_invalid` (unknown, used, expired, wrong or missing verifier, account deleted) · `403 account_disabled` |
| 11 | `GET /v1/me` | yes | none | `200 Account` | 401 |
| 12 | `PATCH /v1/me` | yes | `{"name"}` | `200 Account` | 401 · `422 invalid_name` |
| 13 | `POST /v1/me/password` | yes | `{"current_password", "new_password"}` | `200 AuthResult` with a **new** token: every other device and the page are signed out | 401 · `422 weak_password` · `409 no_password` · 429 · `403 wrong_password` |
| 14 | `POST /v1/me/tokens/rotate` | yes | none | `200 AuthResult` with a new token: sign out everywhere | 401 (also when a reset or another sign-out moved the version meanwhile) |
| 15 | `POST /v1/me/delete` | yes | `{"current_password"?}`: required when the account has a password | `204`, empty body (§5.5) | 401 · `403 wrong_password` (a missing password is not counted as a guess) · 429 |
| 16 | `POST /v1/me/passkeys/options` | yes | `{"current_password"}`. Header `Origin`. | `200 {"challenge", "rp": {"id", "name"}, "user": {"id", "name", "display_name"}, "pub_key_cred_params": [ES256, RS256], "exclude_credentials": [ids], "timeout_ms"}` | 401 · `403 origin_not_allowed` · `409 no_password` · 429 · `403 wrong_password` · `409 too_many_passkeys` (ten) |
| 17 | `POST /v1/me/passkeys` | yes | `{"name", "id", "client_data_json", "authenticator_data", "public_key", "public_key_alg"}`. Header `Origin`. | `201 Account` | 401 · `422 invalid_name` · `403 origin_not_allowed` · `401 passkey_invalid` (also the same registration sent twice) · `409 too_many_passkeys` · `409 passkey_exists` |
| 18 | `DELETE /v1/me/passkeys/{id}` | yes | none | `200 Account` | 401 · `404 not_found` |
| 19 | `POST /v1/me/app-code` | yes | `{"challenge"?}`: a PKCE S256 challenge, 43 base64url characters | `201 {"code", "expires_in", "link"?, "qr_svg"?}`. Without a challenge: 120 s, with `link` and `qr_svg` (the QR code of the page). With one: 60 s, neither key (the app's web sign-in sheet). | 401 (also when the version moved while the code was written: a reset ends the codes, so one written beside it must not survive) · `422 invalid_request` |
| 20 | `POST /v1/auth/supabase` | no | `{"access_token", "invite_code"?}`: what the Supabase project gave the page | `200 AuthResult` (`created: true` for a new account) | `404 provider_disabled` · `401 invalid_token` · `429 busy` (eight questions already wait for the project) · `503 provider_unavailable` · `409 email_in_use` · `403 invite_required` · `403 invite_invalid` · `403 account_disabled` |

**Who needs an invite code.** With `SIGN_UP=open` nobody, and a code that is sent along is not looked at. With `SIGN_UP=invite`
every new account. Route 4 is stricter: it confirms no email, so beside a Supabase project, which does, it takes nobody without a
code, open or not. Otherwise anyone could take an address here and keep its owner from signing in there (`email_in_use`).

**Route 20** asks the project who the token speaks for (`GET /user`): a session that was signed out, a banned or a deleted
user is refused there. The token must be at most five minutes old and is good once, also when the answer is
`invite_required`: the page signs in at the project once more and comes back with a new token and the code. Refused too: someone
anonymous, another role, a token given to another app (`client_id`), a user with a second factor (the page cannot ask for it,
and whoever added one with a stolen password would outlast every reset there), and an email account whose address the project
never confirmed ("Confirm email" switched off). `email` is the one the project has confirmed, or null.
From then on the phone uses the relay's token, and the project is not asked again: a ban or a password changed there ends
nothing here. One thing does: a session that began with the link of a mail, a new account's or "Forgot password?" (its `amr` holds
`otp`, or `recovery` when the mail was asked for with a PKCE challenge). Whoever holds the mailbox holds the account, so whatever
was handed out before ends.

**How the page signs in there** (the section "through the relay's Supabase project" of `index.html`). It reads route 1 and the
project's `GET /settings`, draws the buttons that are switched on, and talks to the project directly: what is typed into those
forms never reaches the relay. Google and Apple: `GET /authorize` with a PKCE challenge, back to the page with `?code=…`,
`POST /token?grant_type=pkce`, then route 20. Email with a password: `POST /token?grant_type=password`, then route
20. Everything else starts with the link of a mail, sent without a challenge, because the mail is often read on another device than
the one that asked for it: a new account (`POST /otp` with `create_user`: nobody chooses a password before the address is proved,
and one a stranger chose at the project before stops working when the owner chooses theirs) and a lost password (`POST /recover`).
The link brings a session behind the `#`. The page asks the project whose it is (`GET /user`), shows that email, asks for a password
(and a name, for a new account), `PUT /user`, renews the session for route 20, which ends every earlier sign-in, and signs out of
the project (`POST /logout?scope=local`, also when the page is left half way). What must survive the way out and back is in the browser's storage: the verifier
(`askrelay.pending`), and for the app's sheet its challenge and state (`askrelay.app`, this tab only). No session of the project is
kept. The challenge is S256, or `plain` on a page without https, where the browser has no hash function: it travels encrypted to the
project either way. The project sends nobody back to a numeric address, so a page opened at one shows the way to `page_url`.

**What moves the token version**, and so ends every earlier token of the user: routes 5, 13 and 14,
route 20 after a password reset at the project, `app.account disable`, `app.pair --revoke`. The four routes also end the app
codes not yet exchanged, so a QR code still on a screen stops working. The Python relay honours the change on
its next request. The Rust relay keeps a user row for 30 s: a token the row refuses makes it read
the row again (at most once a second per user), so a **new** token works at once (or within that
second, when another refused token of the same user has just forced a read), while an **old**
token, or the token of a disabled user, can still open a session or send an ask through the Rust
relay for up to 30 s. A **deleted** user's token is honoured there for the same 30 s but reaches
nothing: the rows are gone at once, `POST /v1/sessions` answers 500 and stores nothing, and an ask
in a deleted session is answered and not stored (one model call, no `asks`, `questions` or
`llm_calls` row; its photo goes with the second sweep, 150 s after the deletion). Run live on
2026-12-10.

**Passkeys.** The relying party is the host of the page. Allowed origins: the origin of
`PUBLIC_URL`, and `http://localhost` on any port. Routes 8, 16 and 17 read the `Origin` header;
routes 9 and 17 check the origin the authenticator signed. A passkey works only at the host it was
made for. The relay answers route 8 for an `http://` `PUBLIC_URL` too; no browser makes a passkey
there, so the page does not offer it. Checked at registration and at sign-in: type, challenge
(signed by the relay, 10 minutes, spent once), origin, the hash of the host, user present and
user verified, the credential id, the signature (ES256, or RS256 with 2048 bits or more), the user
handle, and a counter that must grow when the authenticator counts.

**Links** (scheme `askrelay`, values percent-encoded, `url` from the origin of `PUBLIC_URL`):

| Link | Made by | The app |
|---|---|---|
| `askrelay://pair?url=…&token=…&name=…&kind=mac\|ipad` | `app.pair`, an iPad in Relay mode | stores the token for that relay |
| `askrelay://account?url=…&code=…` | route 19 without a challenge: the page's **Connect an iPhone** | exchanges the code (route 10) and is signed in to the page's account |
| `askrelay://account?url=…&invite=…` | `app.account invite` | opens Create account with the code filled in |
| `askrelay://account?url=…&reset=…&email=…` | `app.account reset` | opens the reset form with the code and the email filled in |
| `askrelay://auth?code=…&state=…` | the page, opened by the app's web sign-in sheet at `<relay>/#app_challenge=<S256>&app_state=<state>` | only the sheet that started it reads it: `state` must match, then route 10 with the verifier |

The page reads three fragments, never sent to the server: `#t=<token>`, `#invite=<code>`, and the
`#app_challenge=…&app_state=…` pair above. From the Supabase project it gets `?code=…` or `?error=…`, and from the link of a mail
`#access_token=…&refresh_token=…&type=signup|invite|magiclink|recovery`. All of them are taken out of the address bar at once, the access log of the
relay cuts every query, and the code is worth nothing without the verifier. A session in the fragment is taken only for a
password, with the email the project gives for it on the card: anybody could send a link with a session of their own.

---

## 7. Practice web page

Served by the Mac relay at `/` as one HTML file with plain JavaScript. It works in Safari on the
iPad and on the Mac. Opened in a browser that is not signed in, it shows a **sign-in card**: Sign in
(email, password, Forgot password?), Create account (name, email, password, and an invite code where one is needed), **Sign in
with a passkey** where the address allows it, and, folded, **Use a token instead**. With a Supabase project the card begins with
**Continue with Google** and **Continue with Apple**, its email forms speak to the project (a mail confirms the address, another one
resets the password), and **Use a password made on this relay** leads to the relay's own accounts. `app.pair` still
prints the page's URL with the token in the fragment (`/#t=…`), and `app.account invite` one with
`#invite=…`. A fragment is never sent to the server or written to its logs. The token field refuses,
without asking the relay, anything that is not shaped like a token, and says what a token is.

* **Account** (a third tab): name, email, ways to sign in; Sign out and Sign out everywhere;
  **Connect an iPhone**, a QR code that signs the app in to this account (one use, 2 minutes, a new
  code at 0:00); Passkeys: the list, Remove, and Add a passkey, which asks for the password again.
  The page has no rename, change password or delete: those are in the app.
* **Opened by the app** (`#app_challenge=…`): only "Sign in to continue in AskRelay", then a link
  back to the app that works once, within one minute.

* **Practice:** one past question at a time, shown the way it was asked: a QCM with its choices
  (usually four), or a sentence with a blank to fill in. The countdown uses the same 5 / 10 / 30 /
  60 s choices. Filters: French, English, or both; QCM, blank, or both.
* **After answering:** right or wrong, the correct answer, and the short explanation. The clock and its bar then show the
  time used out of the limit, green in time and red when the time ran out (§3.6). After a
  wrong choice, only the key-error phrase for that choice. Running out of time counts as wrong.
* **When the relay does not answer:** the page sends the answer again by itself, three times (after 0.5, 1 and 2 s, each
  try limited to 5 s), and says so quietly. Then a toast at the bottom of the practice tab says "Internal errors. Your
  answer was not sent." with **Try again** (the same answer, time and `attempt_id`: the relay stores it once) and **Quit**
  (back to Start). A question that cannot be loaded gets the same treatment. A refusal that cannot change (a 4xx other
  than 408 and 429) goes to the toast at once, a 401 to the sign-in card. Signing out drops the question and its retries.
* **Which question comes next:** never-practised first, then the ones last answered wrong, then
  the least practised.
* **Checking a blank:** an answer that holds a number or a letter of any language is compared by its words: case,
  accents, punctuation and spaces are ignored, but a minus sign counts (`-5` is not `5`) and so do the operators
  `+ < = > ≠ ≤ ≥ ± √ ∞` (`a+b` is not `a-b`, `C` is not `C++`). Marks that make another letter count too (`か`, `が`).
  An answer made only of symbols is compared by its symbols, typed or printed (`<=` is `≤`). Any entry of `accepted` also
  counts. `ponytail: naive normalised match`: what it still confuses is listed in `grade()`, and `tests/test_grading.py` is
  the table of cases. Upgrade to embedding similarity or an LLM grader if correct answers get rejected.
* **History and search:** past questions with their answers, and semantic search across them.
* **Languages:** the page's own text is in French or English (from the browser, with a toggle).

---

## 8. Security, privacy, compliance

* **Fail closed:** the relay exits at startup if `RELAY_SECRET` is missing or shorter than 32
  characters. Every route except `/healthz` and the static page needs a valid signed token. The
  Rust relay also exits if another one holds the database, if a migration is missing, or if
  `LLM_PROVIDER=anthropic` has no key.
* **Users and accounts:** a person gets in with an account, which anyone who reaches the relay can make (`SIGN_UP=invite`: only
  with a code of `app.account invite`), or as a user made by `app.pair --name <name>`, who has a token and nothing else. Either
  way a user only sees their own sessions, questions and attempts (unless `PRACTICE_SCOPE=all`,
  which shares questions for practice only, and which the relay refuses beside `SIGN_UP=open`: every stranger would read them). Whoever can run commands on the Mac owns the relay:
  `app.account` asks for nothing, prints invite and reset codes, and disables accounts.
* **An open door costs money.** Nothing limits how many questions an account asks, and every one is a model call that the owner
  pays. So an open relay belongs on a home network or a tailnet. On the open internet, set `SIGN_UP=invite`, or a spending limit at
  the model's provider. `ponytail:` a number of questions a day for each person, counted where the key is checked, if it is ever needed.
* **Tokens:** `<user id>.<HMAC-SHA256(RELAY_SECRET, user id : token_version)>`. Checked in one
  place per relay (`relay-py/app/users.py`, `relay-rs/src/auth.rs`), against a user row kept 30 s.
  A new password, a reset, Sign out everywhere, `disable` and `--revoke` move the version (§6.5
  says how fast each relay follows). The bearer token alone never adds or changes a way to sign in:
  a new password, a new passkey and deleting the account ask for the current password. It can
  rename the account, rotate the tokens and remove a passkey.
* **A key is not a permission.** An `Idempotency-Key` names an ask; the token says who asks. Until 2026-12-13 a request
  with the key of a *running* ask joined it whoever sent it, and received its answer. Both relays now compare the owner
  before they join, replay or run (409 otherwise). OAuth2 or JWT would not have closed this: they say who is calling, which
  the relay already knew, and the missing check would still have been missing. What they could add here is an expiry date on
  the token, at the price of a refresh flow in the app, the page and three relays. The larger risk left is plain http (below).
* **Passwords:** 8 to 128 characters, not the email, normalised (NFKC), stored as scrypt
  (N = 2^15, r = 8, p = 3, a salt per hash: about 0.2 s and 32 MiB each, on two threads of their
  own). A sign-in costs one hash whether the account exists or not, and has one answer. Five
  failures in 15 minutes lock an email (or, for the current password, a user id) until the oldest
  failure is 15 minutes old. `ponytail:` the counts, like the spent challenges, live in memory: one
  worker, and a restart forgets them.
* **One-time codes:** invite (24 hours), reset (1 hour), app (2 minutes; 1 minute with PKCE). Only
  their SHA-256 is stored; each works once. The relay itself never sends an email: a code reaches a person
  because someone read it on the Mac's terminal or screen.
* **Passkeys, Apple, Google:** §6.5 lists what a passkey must pass. An Apple or Google ID token
  must be signed by a key of the provider's published set, name the provider as issuer and this
  relay's `APPLE_BUNDLE_ID` or `GOOGLE_CLIENT_ID` as audience, be in date, and carry the nonce this
  relay issued (10 minutes, spent once). An identity is never attached to an existing account by
  its email. **No real Apple or Google token has ever been verified, and no real passkey made**
  (§11).
* **Through Supabase:** the project knows the password and confirms the email, and the relay asks it once for each sign-in (§6.5).
  Whoever controls the mailbox controls that account: a reset mail opens it. "Confirm email" must stay on in the project: without it
  anyone can register any address, and the relay refuses every email account the project has not confirmed. Two-factor sign-in
  (MFA) stays off: the page cannot ask for a second factor, and the relay refuses a user who has one. A new account starts with the
  link of a mail, so nobody chooses the password of an address they cannot read. An account of the relay is never joined to one of the project
  by its email. Deleting an account here leaves the user at the project: signing in again makes a new, empty account.
* **What plain http exposes.** At `http://<mac>.local:8000` the password, the token, the one-time
  codes and the photos cross the Wi-Fi unencrypted: anyone on that network who can capture its
  traffic can read them and act as the user. iOS allows plain http only to local names and
  addresses, the app says so on its sign-in screen, and no browser makes a passkey there. Use it
  on a home network you trust. Anywhere else, give the relay its https address (below).
* **Network:** Postgres, the S3 store and the Python relay bind to `127.0.0.1`: only the Rust relay listens on the network. Never port-forward the relay on a router.
  Plain HTTP is for a trusted home Wi-Fi only. On school, office or public Wi-Fi use Tailscale:
  traffic is encrypted, and those networks often block device-to-device traffic anyway.
  `tailscale serve --bg 8000` gives `https://<mac>.<tailnet>.ts.net`. Set `PUBLIC_URL` to it, restart the
  Python relay and connect the phone again (the guide of 2026-12-10, section 8). **Never run by anyone.**
* **Secrets:** LLM keys live only in the relay's `.env` (git-ignored), or in the Keychain of the device that asks the
  model itself: an iPad in Relay mode, or a phone in direct mode, whose user typed their own key. Any other phone stores
  only its relay tokens, in the Keychain. No key ever ships with the app: give a class a relay, not a shared key.
* **Photos:** the phone re-encodes every frame, so there is no EXIF or GPS data. Photos live in
  the local S3 store and are purged after `RETENTION_DAYS`.
* **Providers:** photos go to the configured LLM provider. Check its retention settings. A local
  agent keeps everything on the Mac, but note that an agent such as Hermes has tools (terminal,
  files): only point the relay at an agent you trust with the photos you take.
* **Logs:** one line per ask (`user, ask, deadline, model, status, ttfa_ms, total_ms`, and in the Rust relay the time of each stage) and one per
  account call (`route, status, user id, code`).
  Never images, question text, answers, tokens, emails, passwords or codes. A test reads each relay's log after an ask and
  looks for all of them, and the account and browser tests search the logs for every secret they used.
  The relay never reads the caller's address: behind the front door it is always `127.0.0.1`.
  The words of a search travel in the address (`GET /v1/search?q=…`): a filter on uvicorn's access
  logger (`NoQueryInAccessLog` in `main.py`) cuts every request target at `?`, and
  `test_the_words_of_a_search_are_in_no_log` reads the log of a real uvicorn. The client address
  in that access line is whatever `X-Forwarded-For` says (uvicorn trusts it from `127.0.0.1`):
  it is a log line only, and `--no-proxy-headers` in the start command would pin it.
* **The page** answers with `X-Frame-Options: DENY` and `frame-ancestors 'none'`: no other site
  can show it in a frame.
* **Links:** custom URL schemes can in theory be claimed by another app. That's acceptable
  for a personal setup: sign out everywhere, or revoke and re-pair, if in doubt. The app asks before it
  talks to a relay it does not know ("Connect to <host>? Only continue if this is your own relay."), and before a link signs it
  in to another account of a relay it knows ("Another account"). So does the page, for a `#t=` link of another user.

---

## 9. Operations

```bash
# Every line is run from the repository root.

# One-time setup
cp .env.example .env                                  # set RELAY_SECRET and ANTHROPIC_API_KEY
docker compose up -d                                  # Postgres + pgvector, RustFS (S3)
(cd relay-py && uv sync)
(cd relay-rs && cargo build --release)

# Run, each in its own terminal. The Python relay first: it applies the migrations.
(cd relay-py && uv run uvicorn app.main:app --host 127.0.0.1 --port 8001)
HOST=0.0.0.0 caffeinate -i relay-rs/target/release/relay-rs      # the front door, port 8000. caffeinate keeps the Mac awake.

# An account: Create account on http://localhost:8000 or in the app. With SIGN_UP=invite it asks for a code:
(cd relay-py && uv run python -m app.account invite)
(cd relay-py && uv run python -m app.account reset alice@example.com)   # a forgotten password
(cd relay-py && uv run python -m app.account list)                      # also: disable | enable <email or name>

# Or a user without an account, paired with a token (scan the QR with the iPhone Camera app)
(cd relay-py && uv run python -m app.pair --name alice)

# Tests (fake LLM, test database and bucket). Build relay-rs first: pytest starts both relays.
(cd relay-rs && cargo test --release)
(cd relay-py && uv run pytest -q)
(cd ios && swift test)                                # the app's Core. No Xcode needed.

# Retention
(cd relay-py && uv run python -m app.purge)
```

**Backups:** `bash docs/2026-12-13/supabase/backup.sh`: the database and the photos, each in a file with today's date, into
`~/askrelay-backups`. A backup that fails never touches an earlier one. How to restore is at the top of the script.

**The way back.** Set `ASKS_VIA=python` in `.env` and restart `relay-rs`: it then passes every
request to the Python relay, which answers the asks as it did before. Or stop `relay-rs` and run
the Python relay alone on port 8000. Never both doors at once: a Python relay reachable by phones
beside a `relay-rs` on the same database would write asks the Rust relay does not know about.

---

## 10. Testing strategy

| Layer | What | How |
|---|---|---|
| Relay API | auth (missing, forged, revoked token); session; ask → `accepted`, `answer`, `review`, `done` with rows in `asks`, `llm_calls`, `questions` and the photo in S3; **retry with the same key → same `ask_id`, one `llm_calls` row**; two identical requests at once → one model call; slow model → `timeout` then a `late` answer; ended session → 409; 5 images → 422; 9 MB → 413; PNG → 415; a user can't read another user's session | `relay-py/tests/test_api.py`, `LLM_PROVIDER=fake`, database `askrelay_test`, bucket `askrelay-test` |
| Contract, three runs | the same 26 tests through HTTP only, then Postgres and the photo store: auth fails closed; events in order with rows and photo stored; **events reach the client as they happen** (arrival times on the wire); replay; two at once; a failed ask that runs again under its id; a key that belongs to its user; timeout then late; hard cap; a photo store that hangs (silent, not accepting, after one page) and the retry that stores the rest; time limits that are no limit; 422 / 413 / 415 / 404 / 409; users cannot see each other | `relay-py/tests/test_contract.py`: against the Python relay, the Rust relay, and the Rust relay as a proxy in front of Python (`ASKS_VIA=python`), each started as a subprocess |
| Accounts | every route of §6.5, one thing wrong at a time: bodies (413 / 415 / 422), invite and reset codes (once, expiry, two requests at once), passwords and the lock, Apple and Google ID tokens against a local key set, passkeys with a software authenticator (34 wrong registrations, 27 wrong sign-ins, replay, counters), app codes and PKCE, what moves the token version, deleting an account and the second photo sweep, the command line in its own process, the purge of codes, the logs searched for every secret; an open relay and one that asks for codes; a Supabase project that vouches, refuses, hangs or lies | `relay-py/tests/accounts/`, in process, 214 tests. They run with `SIGN_UP=invite`; `test_open_sign_up.py` opens the door. |
| The page in a browser | Chromium driven through 33 steps, each asserting what is on screen: the card, a password typed in the token field, `127.0.0.1`, the invite link, create account, sign in, add a passkey and sign in with it (a virtual authenticator), Connect an iPhone, expiry, the app's sign-in page, sign out everywhere, reset, the practice link, practice while the relay fails (retry, lost reply, toast, Quit, a 401 that comes late), French, dark and 390-pixel layouts | `relay-py/tests/test_web.py` + `web_flow.js`, against the Python relay and through the Rust one. Skipped without Node and Playwright. `ASKRELAY_WEB_SHOTS=<folder>` keeps screenshots. |
| Anyone signs in, in a browser | 22 steps: Google the first time and again, somebody who says no, the Mac's name over http, registering with an email and opening its link in the same and in another browser, a new password that ends every earlier sign-in, the app's sheet, a numeric address, an account made on the relay, a relay that wants codes, one without a project, a project that is down | `test_web.py` + `web_signin.js` (both flows stand on `web_page.js`), through the Rust relay. The project is `accounts/supabase_project.py`: its replies are those of `supabase/gotrue` v2.199.0. |
| Rust relay, process level | a new token works at once and ends the old one, a refused token costs one read a second, an account made through the front door asks at once; no database round trip before the model call; a second relay on the same database refuses to start; `kill -9` mid-ask then retry keeps the `ask_id`, also in the second run of a failed ask; a failed ask runs again after a restart and a settled one is replayed; 100,000 stored asks load in under a second. With the Python relay behind it: the web page, history, photos, practice and search through the Rust relay; a question stored by Rust is embedded by Python; with Python down the rest returns 502 and asks still answer; asks for a provider without a Rust client go to Python; a configuration that cannot work is refused | `relay-py/tests/test_relay_rs.py`; unit tests with `cargo test` |
| Claude, both relays | a local stand-in for the Messages API. The Rust request equals the SDK's request. Answers before reviews; usage and cost stored; a refusal, a reply cut by `max_tokens`, a reply that is not JSON, an error event after the answers, 429, 400, 529, a dropped connection, a silent provider cut at the hard cap, another model serving the reply; warm-up; logs without content | `relay-py/tests/test_claude.py`. No real call, nothing billed. |
| LLM layer | the answer scanner on partial JSON and on the cases of `shared/scanner_cases.json`, which the Rust unit tests read too; profile parsing; Anthropic request shape (no sampling parameters, schema present, thinking off only for `@off`, no fallbacks for Haiku); refusal → `refused` | the same file, with the SDK client stubbed |
| Practice and search | next question excludes the answer; grading of QCM and blank (symbols, minus signs, operators, scripts, accents, `accepted`); an attempt sent twice counts once; stats; search returns the matching question | `test_api.py`, `EMBED_MODEL=fake`, and `test_grading.py` |
| Live smoke | a real model on real photos, per deadline | the curl in §6.4. It costs money: run it deliberately. |
| App Core | the model through every journey with a scripted transport: first contact and its retries, links, sign-in by every method, the 401 rule, the capture flow, asks, the questions in line, retries, the photos a relay could not store, history, account; the DTOs against real answers captured from both relays (`Samples.swift`); every sentence of `Notice` | `swift test` in `ios/` (Swift Testing, `ios/AskRelayTests/Core`): 306 tests in 29 suites, on Linux in `swift:6.2` and `swift:latest` with warnings as errors. Also part of the Xcode test target. Run on a Mac on 2026-12-13. |
| App Core, live | the real `AppModel` over a real `URLSession` against relays that are running: nine journeys (first contact, account with an invite, answer mode with and without the confirmation, history and search, rename / password / sign out everywhere / reset, the QR code, the passkey sheet's app half, LLM settings, deleting the account) | `ios/Tools/live-test.sh`: 12 tests, twice (through the Rust front door, then the Python relay alone), database `askrelay_live`. Linux Foundation's `URLSession`, not iOS's. |
| App screens, type-check | every file under `ios/AskRelay` compiled in Swift 6 mode against hand-written stand-ins for SwiftUI, UIKit, AVFoundation, AuthenticationServices… | `sh ios/Tools/uicheck/check.sh`: zero errors and zero warnings on both compilers. **It does not prove that Xcode builds the app:** the stand-ins are a subset copied from documentation; it sees no overload the SDK adds, no availability, no layout, nothing at run time. |
| Relay mode units | HTTP parser, time limit, scanner, profiles, Claude request, the note in both kinds of request | `ios/AskRelayTests/RelayModeTests.swift`, 10 tests, Xcode only |
| Relay mode, routes | a time limit that is not offered is 422 and the relay goes on; a failed ask runs again with its key, also after a restart and at the moment it ends; a running one is joined; a model that is cut at the hard limit; the note of each try reaches the model and never the log | `ios/AskRelayTests/RelayServerTests.swift`, 6 tests, Xcode only: the real server on a port of the simulator |
| Direct mode | the switch, the relay remembered behind it, choosing or pairing with a relay ends it, no request to the relay, the words on screen; behind it the whole ask inside the app with the answer before the review, settings read at each request, no key and a refused key, the warm-up, nothing written to the device | `ios/AskRelayTests/Core/AppModelDirectTests.swift`, 10 tests; `ios/AskRelayTests/DirectModeTests.swift`, 7 tests, Xcode only |
| Camera frames | a drawn frame, as the sensor delivers it for each of the four ways to hold the phone, comes out upright and cut like the preview; the same while the simulator's screen really turns, a flip included | `ios/AskRelayTests/CameraTests.swift`, 2 tests, Xcode only. Seen to fail with the two landscapes swapped, and when following the layout. **No camera takes part.** |
| iOS in Xcode | build for the Simulator, the unit tests, then by hand: the link through `simctl openurl`, demo question → answer and review against the Mac relay with the fake model | `xcodebuild` (CLAUDE.md), or `.github/workflows/ios.yml`, started by hand. Run on 2026-12-13 with Xcode 27.2, on simulators of iOS 26.5 and 27.2 (§11). |
| iOS on a device | camera, real network, the local-network alert, the QR code read by the Camera app, the sign-in sheet, passkeys, airplane mode in the middle of an ask → retry → no duplicate, speech, Relay mode on a real iPad | manual: the guide of 2026-12-10. **Never run.** |
| Answer quality and speed | 20–30 photographed questions with known answers, French and English, QCM and blank, each deadline | `evals/` plus a script reporting accuracy, p50 / p95 time to answer and cost per profile |

---

## 11. Build phases

| Phase | Deliverable | State on 2026-11-19 |
|---|---|---|
| **0. Foundation** | compose (Postgres, RustFS), schema, migration runner, users and signed tokens, sessions | Built. Tested. |
| **1. Ask stream** | SSE ask path, flights and replay, deadlines, fake backend, S3 writes beside the call | Built. Tested: retry and two-at-once make one model call, timeout then late answer, hard cap. |
| **2. LLM backends** | Anthropic (profiles, structured output, fallbacks, refusals), OpenAI-compatible (OpenAI, OpenRouter, xAI, agent), warm-up | Built. Request shapes and stream handling tested with stubs. **Never run against a real model.** |
| **3. Memory and practice** | embeddings, search, practice API, web page, purge | Built. Tested, and checked in a browser. The real multilingual model finds a French question from an English query (similarity 0.95). |
| **4. iOS Scanner** | Xcode project, pairing, relay list, camera, ask stream, countdown, cards, speech | Built, no compiler warnings. Checked in the iPhone simulator against the Mac relay. **Camera, speech and real Wi-Fi are not checked on a device.** Replaced by phase 9; commit `5cce7cb` is the last tree of this app. |
| **5. iPad Relay mode** | embedded server, Swift model client, local history, QR | Built. Checked in an iPad simulator with curl and with the iPhone simulator. **The Swift calls to Claude and to OpenAI-compatible providers have never run against a real provider.** |
| **6. Hardening** | Tailscale setup, eval set, then only what the data asks for (hedging, semantic cache) | Not started. |
| **7. Rust ask path** | under 10 ms from request in to model call when 30 phones tap at once: the ask path in Rust, no database round trip before the model call (single writer, keys in memory), the photo upload after the answer, a load generator, one contract suite for both relays, a Claude client, the Python relay behind a proxy | **Done on 2026-12-07** ([BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md)). The Rust relay is the front door on port 8000 and the Python relay runs behind it. With the fake model it holds 2.5 ms median and 8.6 ms p95 at 30 phones (the 10 ms goal at p99 is missed by 0.4 ms), and 1,000 retried taps made no second model call. Against a stand-in provider its Claude client sends the request the SDK sends, and handles refusals, cut replies and provider errors as the Python relay does. **Never run against a real model.** For a relay hosted on several instances, see [BUILD_PLAN_MULTIPROCESS.md](BUILD_PLAN_MULTIPROCESS.md). |
| **8. Accounts** | accounts on the Mac relay (email + password, invite and reset codes printed on the Mac, Apple and Google ID tokens, passkeys), `app.account`, the page's sign-in card and Account tab, Connect an iPhone by QR code, a token check that follows a changed token at once on both relays | **Done on 2026-12-10.** Tested in process, through both relays, and in Chromium with a virtual authenticator. **Never run: a real passkey (Touch ID, Face ID, iCloud Keychain), Safari, an https address or Tailscale, a real Apple or Google token.** |
| **9. App rebuilt** | Core / Platform / Views (§3.3): sign-in, answer mode with a photo button and a confirm-to-send button, history, settings, LLM settings, account | **Built on 2026-12-10, on Linux.** Core: tested there, and live against both relays. Screens: type-checked against stand-ins. **On 2026-12-13, Xcode 27.2:** it builds without a warning, its tests pass, and the Answer tab (reworked that day) was driven in the simulator. **No device run is recorded.** |
| **10. Sign-in for everyone** | `SIGN_UP=open`; Google, Apple and email through a Supabase project (the page signs in there, the relay asks the project once per sign-in, §6.5); an email account starts with the link of a mail; the app's **Continue with Google or email** | **Done on 2026-12-15.** Tested in process, in Chromium against a stand-in project, and against Supabase's own sign-in server (GoTrue 2.199.0) on this Mac. **Never run: a hosted Supabase project, a real Google or Apple account, a real mail service, a device.** |

**What is verified, and by what (2026-12-10, the new look and the new file layout on 2026-12-13).**

| What | Verified by | Not verified |
|---|---|---|
| The 20 account routes, the token rules, the command line | `tests/accounts/` (221, with a stand-in Supabase project; on 2026-12-15 also Supabase's own sign-in server in Docker), `test_relay_rs.py` (4 of its 15), each ordering rule broken once and seen to fail | the real key sets of Apple and Google; a hosted Supabase project; the 150 s wait itself (the test shortens it) |
| The page | `test_web.py` in Chromium, Python and Rust in front; the quiz also looked at in WebKit on a Mac | Safari itself and an iPhone; VoiceOver; a real authenticator; the QR code read by a camera |
| The app's Core | `swift test` (295), `live-test.sh` (12 × 2) | macOS and iOS: the Keychain store, the iOS `URLSession` transport, `ASWebAuthenticationSession` |
| The app's screens | `uicheck` (67 files on 13 December; 70 now, not run since); the Xcode build; `ThemeTests`. The new look: about 180 screenshots, before and after, light, dark, large text, upright and on its side, and the running app against both relays (fake model) on iPhone 17 with iOS 27.2 and iPhone 17 Pro with iOS 26.5; Relay mode on an iPad simulator. On 2026-12-13 a scripted run in the simulator against the Python relay (fake model): pair by link, one and two pages, send, answer, the time limit in Settings, a notice, upright and on its side, on iPhone SE, 13 mini and iPad mini, up to the largest text size | **the live camera picture, above all on its side** (the simulator has no camera); VoiceOver; the sign-in, account and relay screens beyond their build; the permission alerts; whether the sign-in sheet keeps the `#…` part of its start address and returns by itself |
| Sign in with Apple, Google | the relay's checks, against test keys; the app's Google flow with a scripted transport | any real sign-in; the Google console steps; the Apple capability |
| The update of an existing database | migration 003 applied to a database of commit `5cce7cb` with a user in it; its token still accepted | the developer's own database |
| A real model | nothing | still never called, in Python, Rust or Swift |

**Direct mode, 2026-12-15** (§3.5). `RelayCore` also answers inside the app, behind `DirectTransport`; it now keeps the
connection to the provider warm, for Relay mode too; a missing and a refused key have sentences of their own; "Search needs
the Mac relay." in place of "this relay has no such route (404)". Verified: `swift test` 306 in 29 suites on a Mac;
`xcodebuild test` 334 in 34 suites (iPhone 17 simulator, iOS 26.5); `uicheck` OK on 75 files with `swift:6.2`. The engine's
tests were seen to fail with the code broken in five ways. One scripted run in the simulator against a stand-in provider: from
the Welcome screen to an answer and its review, no key, Try again, a second question, History, search, a new launch, off
again; the ask went out on the connection the warm-up had opened. One request with an invalid key reached the real Claude
API and was refused (401). **Not verified: an answer of a real model, a real device, a mobile connection, how long a provider
keeps the warm connection open, `swift test` on Linux.** The relays were not touched and their suites not run.

**Sign-in for everyone, and the comments, 2026-12-15** (Apple M3, a busy Mac). `SIGN_UP=open` by default; Google, Apple and email
through a Supabase project (§6.5, route 20); the app's **Continue with Google or email**; then the fixes of a security review:
an email account starts with the link of a mail, a second factor or an unconfirmed address is refused, a reset ends the app codes
written beside it, a link to another account asks first. Verified: `relay-py/tests` 492 passed, 1 skipped by design, the three
browser flows included; `relay-rs` 18 passed, clippy and `cargo fmt` clean; `swift test` 299 in 28 suites; `uicheck` OK on 70
files. Each fix of the review broken once and seen to fail (eleven breaks). Against Supabase's own sign-in server (GoTrue 2.199.0
in Docker on this Mac, a stand-in for Google, a mail sink): Google by name and at localhost, a refusal at Google, an account by the
link of a mail opened on another device, a stranger's password made dead, a reset in another browser that ends the earlier
sign-ins, a link for an address that has an account, the app's sheet, a numeric address, an older account, pictures: 12 of 12. In
the simulator: Google through the app's sheet, an account made in it, the link of the mail in Safari. Every function's comment says
where it stands, in two to eight sentences: 1,834 comments in 189 files, the code unchanged (`check.py same`). Not run: a hosted
Supabase project, a real Google or Apple account, a real mail service, a device, a real model. With direct mode, merged the same
morning: `relay-py/tests` 492 passed; `swift test` 310 in 29 suites; `xcodebuild test` 338 in 34 suites (iPhone 17 simulator,
iOS 27.2); `uicheck` OK on 75 files. One test of direct mode now says yes to the pairing link of another user, which since the
review waits for that yes.

**App tests on 2026-12-13** (the reworked Answer tab): `swift test` on a Mac 278 passed in 27 suites;
`xcodebuild test` 286 passed in 29 suites (Xcode 27.2, iPhone 13 mini simulator, iOS 27.2); `uicheck`
OK on 39 files with `swift:6.2`, not run with `swift:latest`. `live-test.sh` was not run: no request,
no DTO and no rule of Core changed.

**Every suite on 2026-12-13, after the new file layout, the new look and the comments** (Apple M3, idle): `relay-py/tests`
279 passed, 1 skipped by design, the two browser tests included; `relay-rs` 17 passed, clippy and `cargo fmt` clean;
`swift test` 278 in 27 suites; `xcodebuild test` 289 in 30 suites (iOS 27.2; also iOS 26.5 before the comments); `uicheck` OK
on 67 files with `swift:6.2`; `live-test.sh` 12 of 12 on both rounds, with a port forward added for Docker on a Mac. `burst`,
30 phones, three passes each in turn: p50 1.8 to 1.9 ms before the new layout and 1.5 to 1.9 ms after, p95 2.5 to 3.5 ms and
2.2 to 3.4 ms; 200 taps sent twice made 200 model calls. No real model was called and nothing ran on a device.

**Known mistakes, found by reading every function on 2026-12-14, not fixed.** The first was reproduced, the others were read.

| Where | What happens |
|---|---|
| `relay-py`, `run_ask` and `build_questions` | a model that is held by no schema (`LLM_STRUCTURED=prompt`, as with `agent`) and answers `{"answers": 3}` ends the stream without `done`: the ask stays `pending`, no `llm_calls` row is written, and the app's retries call the model again. The Rust relay ends such an ask as `failed`. |
| App, `AppModel.open` (links) | a link to a relay that is opened in Relay mode leaves the iPad's server running: `RelayHost.stop` is not called, and Relay mode cannot start again before the app is restarted. |
| App, `LLMClient.anthropicBody`, `openAIRequest` | the schema passes through a dictionary and loses its order, so `answers` first is left to chance on the iPad relay. |
| `relay-rs`, `decide` | a session that `app.purge` has deleted stays in memory: a question asked in it is answered and paid for, but cannot be stored. |
| both Mac relays, the user cache | an id that does not exist is remembered and never forgotten: made-up tokens let it grow. |
| `relay-py`, `openai_client` | idle connections close after 5 s, not 120 (§4.4): the warm-up does nothing for these providers. |
| App, `newSession` and `select`, from Settings | the warm-up every 25 s starts although the answer screen is closed, until the Answer tab was opened and left. |
| App, `refreshStatus`, `rename`, `changePassword`, `loadSession` | a late or cancelled reply of a relay that was left is shown for the one in use; a session whose error went to the banner stays on "Loading the session…". |
| `relay-rs`, `s3.rs` | only `http://` photo stores work. |
| App, `attemptSignIn` (read on 2026-12-15) | `cancelSignIn` cancels the first contact only: a sign-in that succeeds after Cancel, or after another relay was chosen, still saves that relay and opens its session. |
| App, `signInWithApple` (read on 2026-12-15) | the nonce sent is the one current when Apple's sheet closes; if a first contact replaced it meanwhile, the relay answers `nonce_invalid`. |
| App, invite and reset links (read on 2026-12-15) | for a relay the phone is signed in to, the sign-in screen opens without Cancel: the way back is **Use another relay**. |
| Page, `signedOut` (read on 2026-12-15) | the history list and the account facts of the person before stay in the hidden sections: whoever signs in next by a practice link sees them until the relay answers, and for good when that request fails. |
| Page, `showQr`, `loadAccount` (read on 2026-12-15) | a reply that comes after a sign-out is still drawn: a live QR code, or the account of the person before, can be left for the next person. |
| Page, `connect` (read on 2026-12-15) | a 401 that comes late, for an older token, signs out whoever signed in meanwhile: `api` and `call` compare the token, `connect` does not. |
| Page, `loadHistory` and the search (read on 2026-12-15) | a request that fails is not caught, and the page says nothing. |
| Page, `applyLanguage` (read on 2026-12-15) | a change of language while a question runs leaves Start on the button after the answer, instead of Next question. |

**Words for the model on Try again, and the comments of the Rust relay, 2026-12-13** (late evening; a busy Mac). Try again opens a
sheet for words that go to the model in `note` (§3.3); the iPad relay reads `note` too (§3.5). Every `///` of `relay-rs` became
`/** … */`: `cargo doc` gives the same 173 pages and the code is unchanged. Verified: `relay-py/tests` 453 passed, 1 skipped by
design, with a check that the typed words are what both relays send to Claude; `relay-rs` 18 passed, clippy and `cargo fmt`
clean; `swift test` 295 in 28 suites; `xcodebuild test` 316 in 32 suites. A scripted run of the sheet in the simulator against a
stand-in relay, up to the largest text size on an iPhone SE. Prepared and not switched on: sign-in through an OAuth2 server and
PostgreSQL on Supabase (`docs/2026-12-13/sign_in_and_supabase.html`). Not run: a real model, a real device, VoiceOver, `uicheck`.

**The seven older bugs, fixed on 2026-12-13** (evening; Apple M3, not idle). What changed: a failed ask is not settled, a key
belongs to its user, the photo store gets 3000 ms and `done` says `photos_stored` (§4.3, §6.3); questions stand in line on
the phone, Try again starts afresh, the photo prompt (§3.3); the iPad relay's `TimeLimit` (§3.5); the practice page sends
again and has a toast, grading reads symbols and minus signs (§7). Verified: `relay-py/tests` 453 passed, 1 skipped by design,
the two browser tests included; `relay-rs` 18 passed, clippy and `cargo fmt` clean; `swift test` 292 in 28 suites;
`xcodebuild test` 311 in 32 suites (iPhone 17 simulator, iOS 27.2). The app's Core against both relays, 12 of 12 in both rounds, in
a copy of `live-test.sh` that runs `swift test` on the Mac instead of in Docker. One scripted run of the Answer tab in the
simulator against both relays: three questions in line; a photo store that hangs (answer at 1.5 s, `done` at 4.7 s with
`photos_stored: false`), Try again while it hangs and once it is back, Quit; a failed ask answered under its id on Try again.
`burst`, 30 phones, old and new in turn, three passes each on a busy Mac: p50 2.1 to 3.5 ms before, 2.3 to 3.3 ms after; 200 taps
sent twice made 200 model calls. Not run: `uicheck`, Linux, Safari, VoiceOver, a real iPhone or iPad, a real model.

**Test suites on 2026-12-10:** `relay-py/tests` 279 passed, 1 skipped (`test_accounts.py`, now `tests/accounts/`, 183,
`test_api.py` 22, `test_contract.py` 11 in each of its three runs, one of them skipped by design
for the Rust relay alone, `test_relay_rs.py` 11, `test_claude.py` 29, `test_web.py` 1 in each of
its two runs). `test_claude.py :: test_answers_go_out_before_the_reviews_and_usage_is_stored` no
longer measures a 100 ms gap: the stand-in holds the stream until the test has the answer.
`relay-rs` 13 unit tests,
clippy clean. `ios`: `swift test` 278 passed in 27 suites (290 in 28 on Linux, where the 12 live
tests are compiled and skipped); `live-test.sh` 12 of 12 on both rounds; `uicheck` OK on 39 files.
`xcodebuild test`: not run.

**Test suites on 2026-12-07:** `relay-py/tests` 88 passed (`test_api.py` 22, `test_contract.py` 10 in
each of its three runs, `test_relay_rs.py` 7, `test_claude.py` 29). `relay-rs` 12 unit tests, clippy
clean. `ios/AskRelayTests` 10 passed, and no Swift file has changed since 2026-11-19.

**What to do next, in order:**
1. Put a real key in `.env` (`LLM_PROVIDER=anthropic`, `ANTHROPIC_API_KEY`) and run the smoke test of
   §6.4 once per deadline. This is the first real check of the Claude request and of the time to answer.
   It goes through the Rust relay. Run it once more with `ASKS_VIA=python`: the answers should not differ.
2. A real iPhone (pick your team in Signing & Capabilities) and the device rows of §10. First the
   camera with the phone on its side, turned each way: the live picture and the photo must both be upright.
3. Build the eval set (Phase 6) and let it decide the default profile of each deadline.

---

## 12. Risks and mitigations

| Risk | Mitigation |
|---|---|
| The model misses the deadline | Deadline profiles; `timeout` event and a late answer instead of nothing; measure p95 per profile; then fast mode, a faster model for that tier, or hedging |
| Wrong answers at the 5 s tier (no thinking) | Confidence shown and low confidence flagged; the review explains the answer; use 10 s or more for logic questions |
| Glare, blur or moiré in a video frame | 4K frames scaled down, continuous autofocus; the model reports `issues`; the image size is a setting |
| The answer scanner depends on the model writing `answers` first | The prompt and the schema order ask for it. If a model doesn't, the answer arrives later but is still correct. |
| Wi-Fi blocks phone-to-relay traffic (client isolation) | Tailscale |
| The Mac sleeps, or the iPad app leaves the foreground | `caffeinate -i` on the Mac; the iPad relay keeps the screen on and says so |
| Provider outage or refusal | SDK retry in the Python relay (the Rust relay makes one attempt), server-side fallbacks on Claude (not Haiku), a clear `refused` or `failed` card; switch `LLM_PROVIDER` without an app release |
| An agent backend (Hermes) is slow or wraps JSON in prose | `prompt` mode extracts the JSON; use the 30 s and 60 s deadlines |
| Duplicate charges on retry | Idempotency-Key + `asks.client_id unique` + in-flight map. A retry after a failure is a second attempt on purpose, with its own `llm_calls` row. In the Rust relay: one writer, enforced by a lock, and every key in memory. |
| A password or token read on the Wi-Fi (plain http) | The app warns on its sign-in screen; the QR code and passkeys keep the password off the network; https through Tailscale (§8) |
| Three implementations drift apart (Python, Rust, Swift) | Shared prompt and schema files, one contract (§6). One black-box suite runs against the Python and the Rust relay, and a stand-in provider compares their Claude requests. The Swift relay has its own contract tests. |
| The Rust front door misbehaves | `ASKS_VIA=python`, or the Python relay alone on port 8000 (§9) |
| The Python relay is down | Asks still answer. Practice, search and history return 502 until it is back, and the questions stored meanwhile are embedded once it is. |
| The Mac sleeps during a load measurement | It gives wrong numbers and no error (it happened: a 65 ms p95). `caffeinate -is` around `burst`; `pmset -g log` tells whether it slept. |
