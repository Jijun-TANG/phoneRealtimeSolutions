# AskRelay: Build Plan

Point an iPhone at a quiz question (on paper or on another screen), tap once, and get the
answer inside a deadline of 5, 10, 30 or 60 seconds, like a contestant in a general-knowledge
competition. A relay (this Mac, or an iPad) calls the vision LLM. Every question is stored, and
a practice web page lets users train on past questions.

| | |
|---|---|
| Status | Plan v2.1. Built on 2026-11-19. On 2026-12-07 the ask path moved to a Rust relay in front of the Python one ([BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md)). §11 says what is verified and what is not. |
| Supersedes | Plan v1.0 (2026-11-17) and `iphone-screen-llm-kit/` (screen-streaming prototype, only as a reference) |
| Owner roles | iOS developer · AI engineer · AI architect |

---

## 0. Assumptions and scope

**Assumptions** (change these first if any is wrong):

1. **Read, understand, analyse and answer in 1–30 seconds.** The program must be lag-free:
   after the tap, the request reaches the LLM almost instantly and everything that is not model
   inference takes close to zero time. One question request is open at a time. The model reads
   the text in the image, recognises the kind of question (multiple choice, or a blank to fill)
   and writes the answer. The wait is bounded by a deadline: `RESPONSE_WAIT_MAX_SECONDS`,
   default 10, selectable 5 / 10 / 30 / 60.
2. **The input is the iPhone camera, not the iPhone's own screen.** The questions sit on paper
   or on another device. ScreenCaptureKit, ReplayKit and the frame-gating logic of the old kit
   are dropped.
3. **The relay is this Mac or an iPad, and the user picks the relay device in the app.**
   Each user has one question request open at a time. Several users can be connected at once,
   each in their own session. Devices are on the same Wi-Fi or on a Tailscale tailnet.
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
    RS["relay-rs, port 8000<br/>the ask path: sessions, asks<br/>Claude or fake"] -- "everything else<br/>127.0.0.1:8001" --> API[FastAPI app<br/>main.py]
    API --> LLM[llm.py<br/>anthropic / openai-compatible / fake]
    API --> ST[store.py]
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
  R->>S: put photo (starts once the answer is out)
  A-->>U: answer in large type, countdown stops, optional speech
  L-->>R: ..."reviews":[...]} (rest of the stream)
  R-->>A: SSE review {questions: text, choices, explanation, key errors}
  R->>D: insert llm_calls + questions, ask → answered
  R-->>A: SSE done {status, ttfa_ms, total_ms, overhead_ms}
  R-)D: background: the Python relay embeds question_text
  Note over A,R: no answer by the deadline → SSE timeout, the answer is shown as late when it arrives
```

### 1.3 Architecture decisions

| # | Decision | Why | Rejected alternatives |
|---|---|---|---|
| D1 | **One tap = capture + send.** The app keeps the newest camera frame (`AVCaptureVideoDataOutput`) and encodes it on tap. | No shutter delay and no review step: capture costs tens of milliseconds, which the deadline requires. | VisionKit document scanner (several steps per question); `AVCapturePhotoOutput` (better pixels, but hundreds of milliseconds of capture and resize) |
| D2 | **One POST per ask, answered as a Server-Sent Events stream** | The answer can be shown the moment the model has written it, seconds before the explanation is finished. Still plain HTTP: curl-friendly, retryable. | Request/response JSON (the user waits for the whole explanation); WebSocket (reconnection logic for no gain) |
| D3 | **Idempotency-Key per ask, with event replay** | Flaky Wi-Fi leads to retries. A retry joins the running ask or replays the stored result. It never triggers a second LLM call. | Hoping retries don't happen |
| D4 | **The relay holds every LLM secret.** The phone only holds its own relay token. | A key in an app bundle can be extracted. Switching provider or model needs no app release. | Calling the LLM directly from the phone |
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

---

## 2. Repository layout

```
phoneRealtimeSolutions/
├── CLAUDE.md
├── README.md
├── docs/BUILD_PLAN.md            ← this file
├── iphone-screen-llm-kit/        ← previous prototype: reference only, never edited
├── docker-compose.yml            ← Postgres 17 + pgvector, RustFS (S3)
├── .env.example
├── .gitignore
├── shared/                       ← one source of truth for both relays
│   ├── system_prompt.txt
│   ├── answer_schema.json
│   └── scanner_cases.json        ← test vectors: the Python and the Rust answer scanner must agree on them
├── relay/                        ← the Python relay: behind the Rust one, on 127.0.0.1:8001
│   ├── pyproject.toml
│   ├── migrations/001_init.sql, 002_pre_model.sql
│   ├── app/
│   │   ├── config.py             ← environment → constants, deadline profiles
│   │   ├── main.py               ← FastAPI routes, auth, ask orchestration (SSE)
│   │   ├── llm.py                ← prompt, schema, answer scanner, backends
│   │   ├── store.py              ← Postgres pool and SQL, S3, embeddings
│   │   ├── pair.py               ← creates a user and prints the pairing QR
│   │   ├── purge.py              ← retention
│   │   └── web/index.html        ← practice web page (no build step)
│   └── tests/
│       ├── test_api.py           ← 22 tests in process: fake model, test database, test bucket
│       ├── test_contract.py      ← 10 black-box tests, run three times: Python, Rust, Rust as a proxy
│       ├── test_relay_rs.py      ← 7 process-level tests of the Rust relay (lock, kill -9, startup, the two relays as one)
│       └── test_claude.py        ← 29 tests: both relays against a stand-in for the Messages API
├── relay-rs/                     ← the Rust relay: the front door on port 8000 (BUILD_PLAN_RUST.md)
│   ├── Cargo.toml
│   └── src/
│       ├── main.rs               ← router, sessions, single-writer lock, startup load, proxy to the Python relay
│       ├── ask.rs                ← the ask route, flights, the ask itself
│       ├── auth.rs, config.rs    ← signed tokens; environment and deadline profiles
│       ├── store.rs, s3.rs       ← every SQL statement; photo upload signed by hand
│       ├── llm.rs                ← answer scanner, Claude over the Messages API, the fake model
│       └── bin/burst.rs          ← load generator: burst, retry, dbhop
├── .claude/launch.json           ← starts both relays from the Claude Code preview: `relay` (8000), `relay-python` (8001)
└── ios/
    ├── AskRelay.xcodeproj
    ├── Info.plist                ← URL scheme, local networking, Bonjour service
    ├── AskRelay/
    │   ├── AskRelayApp.swift     ← @main, pairing deep link, role switch
    │   ├── AppModel.swift        ← @Observable state: relays, session, asks
    │   ├── ScannerView.swift     ← camera, Ask button, countdown, answer and review cards
    │   ├── SettingsView.swift    ← relay picker, deadline, image size, speech
    │   ├── Camera.swift          ← capture session, newest-frame snapshot → JPEG
    │   ├── RelayClient.swift     ← HTTP + SSE client, DTOs, multipart
    │   ├── Keychain.swift
    │   ├── Speaker.swift         ← from the old kit
    │   └── Relay/                ← Relay mode (iPad)
    │       ├── HTTPServer.swift  ← Network.framework listener, HTTP/1.1, SSE
    │       ├── LLMClient.swift   ← Anthropic and OpenAI-compatible streaming
    │       ├── RelayCore.swift   ← routes, sessions, idempotency, local history
    │       └── RelayModeView.swift
    └── AskRelayTests/            ← Swift Testing: contract (SSE, DTOs, multipart) and Relay mode (HTTP parser, scanner, profiles, Claude request)
```

**Reused from `iphone-screen-llm-kit/`:** `Speaker` (speech with audio ducking), the bearer-token
helper (now fail-closed and per user), and the OpenAI-compatible client setup. Dropped: frame
diffing, motion gating, SKIP handling, WebSocket.

---

## 3. iOS app (AskRelay)

### 3.1 Platform and stack

| Item | Choice |
|---|---|
| Devices | Universal: iPhone and iPad. Deployment target iOS 18.0. |
| Toolchain | Xcode 26 or later, Swift 6 language mode, strict concurrency |
| UI and state | SwiftUI, Observation (`@Observable`), one `@MainActor` `AppModel` |
| Networking | `URLSession` async/await and `bytes(for:)` for SSE. No third-party packages. |
| Capture | `AVCaptureSession` + `AVCaptureVideoDataOutput` (newest frame on tap). `PhotosPicker` for screenshots. A built-in demo question when there is no camera (simulator). |
| Embedded relay | Network.framework `NWListener` (Relay mode) |
| Speech | `AVSpeechSynthesizer` through the reused `Speaker` |
| Secrets | Keychain for relay tokens and, in Relay mode, the LLM API key |

### 3.2 Info.plist

| Key | Value | Why |
|---|---|---|
| `NSCameraUsageDescription` | "Point the camera at the question you want answered." | camera |
| `NSLocalNetworkUsageDescription` | "Connect to your AskRelay relay on this network." | reaching the relay on the LAN, and accepting phones in Relay mode |
| `NSBonjourServices` | `_askrelay._tcp` | Relay mode advertises itself, which also triggers the local-network prompt |
| `NSAppTransportSecurity` → `NSAllowsLocalNetworking` | `YES` | plain HTTP to `*.local` names and LAN addresses. Not needed with Tailscale HTTPS. |
| `CFBundleURLTypes` | scheme `askrelay` | pairing deep link |

### 3.3 Roles, screens and state

The app has two roles, chosen in Settings:

* **Scanner** (default, iPhone): camera → Ask → answer → review.
* **Relay** (iPad): the device becomes a relay other phones pair with (§3.5).

```
no relay ──(scan pairing QR)──▶ ready ──tap Ask──▶ waiting(deadline) ──answer──▶ answered ──review──▶ ready
                                              │                          ▲
                                              └── deadline passes ──▶ time's up ──(late answer)──┘
```

* **Scanner screen:** live camera, deadline picker (5 / 10 / 30 / 60 s), one large **Ask** button,
  the active relay with a status dot, and the list of asks (newest first).
* **While waiting:** a countdown ring from the tap. The Ask button is disabled: one request at a time.
* **Answer card:** the answer in very large type (the choice letter, or the word to fill in),
  the time from tap to answer, and a breakdown line: `LLM 2.9 s · overhead 0.3 s`.
  A late answer is marked "late".
* **Review card** (arrives after the answer): the question's text, the choices with the correct
  one marked and the key-error phrase under each wrong one, the short explanation, the confidence
  (below 0.6 shows "check this"), and any `issues` such as "blurry".
* **Settings:** relay list (name, kind, round-trip time), choose the active relay, remove a relay,
  photo size (1280 / 1568 / 2048 px), speak answers, who answers each deadline, start a new
  session, open the practice page, and "Use this device as a relay".
* During a session `isIdleTimerDisabled = true`, so the screen doesn't lock.
* Every launch, and every relay switch, opens a new session (a new round). Earlier questions are on the
  practice page. "Start a new session" in Settings does the same without relaunching.

### 3.4 Latency rules on the phone

| Rule | How |
|---|---|
| No capture delay | The newest video frame is kept in memory. On tap it is scaled to the chosen long edge and JPEG-encoded off the main thread (target: under 50 ms). |
| Small upload | 1568 px long edge, JPEG quality 0.7: about 250–400 KB, and about 2–2.5k image tokens, which also shortens the model's time to first token |
| Warm connections | When the scanner appears and every 25 s after, `POST /v1/warm` keeps phone → relay and relay → provider connections open |
| The session exists before the first tap | The session is created when the scanner appears, not on the first ask. If the relay has forgotten it (404), the app opens a new one and sends the same ask again. |
| Answer first | The UI reacts to the SSE `answer` event. It doesn't wait for `review` or `done`. |
| Measured, not assumed | The app times tap → answer. The relay reports `ttfa_ms` (its own time to the answer) and `overhead_ms`. The card shows the difference. The phone's capture time travels in `X-Client-Prep-Ms` and is stored. |

`URLSession.AsyncBytes.lines` drops empty lines, so the SSE reader doesn't rely on the blank line
between events: it dispatches on each `data:` line with the last `event:` name it saw.

### 3.5 Relay mode on the iPad

An iPad can't run the Python relay, so the app itself contains a small relay with the same HTTP
contract (§6). Choosing "Use this device as a relay" in Settings:

1. starts an HTTP listener (default port 8010) and advertises `_askrelay._tcp`;
2. shows a pairing QR code (`askrelay://pair?url=http://<ipad-address>:8010&token=…&name=…&kind=ipad`);
3. asks for the LLM provider and API key (stored in the iPad's Keychain);
4. shows a live log of asks with their timings.

| Capability | Mac relay | iPad relay |
|---|---|---|
| Answer and review stream, deadlines, profiles, idempotent retries | yes | yes |
| Providers | Anthropic, OpenAI, OpenRouter, xAI, local agent | Anthropic, OpenAI-compatible (set the URL), fake |
| Storage | PostgreSQL + pgvector + S3 | local JSON history + photo files |
| Users | signed token per user | one token for the device |
| Semantic search, practice web page | yes | no (use the Mac relay) |
| Runs in the background | yes | no: iPadOS suspends it, so keep the app open |

The prompt and the JSON schema come from `shared/`, which both relays read, so they can't drift.

---

## 4. Relay (on the Mac: Rust in front, FastAPI behind)

Two processes share the database, the photo store and `shared/`. **`relay-rs`** listens on port
8000 and answers `/healthz`, `/v1/warm`, sessions (create, read, end) and asks, for the `fake` and
`anthropic` providers. Everything else it passes on, as a stream, to the **Python relay** on
`127.0.0.1:8001`: practice, search, history, photos and the web page. With `ASKS_VIA=python`, or
with an OpenAI-compatible provider, it passes every request on and the Python relay answers the
asks too. §4.3 and §4.4 describe the ask path of both relays, and say where they differ.

### 4.1 Stack

| Item | Choice |
|---|---|
| Runtime | Python 3.12+, managed with `uv`. `relay/.python-version` pins 3.12: on 3.15 `uv sync` fails, because `onnxruntime` (under `fastembed`) has no wheel for it yet. Which 3.12 is the user's choice: `uv sync --python <path>`, once. |
| Web | FastAPI + uvicorn (uvloop, httptools), **one worker** (in-flight asks live in memory), fully async |
| DB driver | psycopg 3 (async) + `psycopg_pool`, raw SQL, no ORM. `pgvector` adapter. |
| Object store | `boto3` against RustFS (any S3-compatible server), called through `asyncio.to_thread` |
| LLM | `anthropic` SDK (`AsyncAnthropic`) for Claude, `openai` SDK (`AsyncOpenAI`) for OpenAI-compatible providers |
| Embeddings | `fastembed`, run in a thread |
| Misc | `python-multipart` (uploads), `qrcode` (pairing), `python-dotenv` |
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
LLM_MODEL=                       # one model for every deadline. Required for non-anthropic providers.
PROFILE_5=                       # per-deadline override: model@effort[+fast]
PROFILE_10=
PROFILE_30=
PROFILE_60=
LLM_STRUCTURED=                  # schema | prompt. Default: schema, and prompt for agent.
LLM_WARM=connection              # off | connection (free) | schema (one tiny billed request that compiles the schema)
REPLY_LANGUAGE=                  # empty = language of the question
FAKE_TTFA_S=                     # LLM_PROVIDER=fake only: seconds until the answers (default 0.06)
FAKE_REVIEW_S=                   #   and from the answers to the review (default 0.06)

# --- two relays: Rust in front on port 8000, Python behind it
ASKS_VIA=rust                    # rust | python. python = the way back: the Rust relay passes every request on.
PYTHON_RELAY_URL=http://127.0.0.1:8001   # where the Rust relay finds the Python relay
EMBED_EVERY_S=30                 # how often the Python relay embeds the questions the Rust relay stored

# --- behaviour
RESPONSE_WAIT_MAX_SECONDS=10     # default deadline when the phone sends none: 5 | 10 | 30 | 60
REVIEW_GRACE_SECONDS=30          # the call is cancelled at deadline + grace
MAX_IMAGES_PER_ASK=4
MAX_IMAGE_BYTES=8000000
EMBED_MODEL=sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2   # 384-d, French + English
PRACTICE_SCOPE=own               # own | all (train on everyone's questions)
RETENTION_DAYS=30
RELAY_NAME=                      # shown in the app. Default: this Mac's name.
PUBLIC_URL=                      # what phones use. Default: http://<LocalHostName>.local:8000
```

### 4.3 Ask handling (the critical path)

`POST /v1/sessions/{id}/asks`. Steps 1–4 are everything that happens before the model call.

1. **Auth, no I/O:** split the bearer token into `user_id.signature`, recompute the HMAC with
   `RELAY_SECRET`, compare in constant time. The user row (name, `token_version`, revoked) comes
   from a 30-second in-memory cache.
2. **Validate in memory:** `deadline_s` is one of 5 / 10 / 30 / 60 (422 otherwise), 1 to
   `MAX_IMAGES_PER_ASK` files (422), each at most `MAX_IMAGE_BYTES` (413), each starting with the
   JPEG magic bytes `FF D8 FF` (415).
3. **Join or create the flight:** `INFLIGHT.setdefault(client_id, Flight())`, with no `await`
   in between. A second request with the same key gets the same flight and replays its events.
4. **One DB round trip:** the session belongs to this user and is open (404 / 409 otherwise), and
   no finished ask exists for this key. A finished one is replayed as events with no LLM call.
   **In the Rust relay steps 3 and 4 are one lookup in memory, with no round trip:** it is the
   only writer of asks and loaded every key and session at startup (D16).
5. **Start the model stream** with the profile of the deadline (§4.4). **Beside it**, as a
   separate task: insert the `asks` row (`pending`).
6. **`answer` event** the moment the `answers` array is complete in the stream. If the deadline
   passes first, a `timeout` event is sent, and the answer is marked `late` when it arrives.
   **Then the photo upload starts.** It is awaited before `done`. Started beside the model call,
   it competed with the asks arriving in the same burst (§4.6).
7. **`review` event** when the stream ends: question text, choices, explanation, key errors.
8. **Store in one transaction:** `llm_calls` (always, also for errors), `questions`,
   `asks.status / ttfa_ms / total_ms`. Then the `done` event.
9. **Background:** the Python relay embeds the new `question_text` values: at once for an ask it
   answered itself, within `EMBED_EVERY_S` (30 s) for an ask the Rust relay stored.

The call is cancelled at `deadline_s + REVIEW_GRACE_SECONDS`. A phone that disconnects doesn't
cancel the ask: it finishes and is stored, and a retry replays it.

```python
INFLIGHT: dict[UUID, Flight] = {}
# ponytail: in-memory in-flight map, so one uvicorn worker only. Move to a pending-row lock
# (SELECT ... FOR UPDATE SKIP LOCKED) plus LISTEN/NOTIFY if the relay ever runs several workers.
```

**Concurrency:** every ask is its own asyncio task with its own DB transaction. Users don't
block each other. The pool holds up to 10 connections. S3 and embedding calls run in threads.
In the Rust relay every ask is a tokio task, and the runtime uses every core.

### 4.4 LLM layer (`llm.py`, `relay-rs/src/llm.rs`)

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

**The same backend in Rust** (`relay-rs/src/llm.rs`). There is no official Rust SDK, so the relay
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
`FAKE_REVIEW_S`). A `note` such as `fake:ttfa=0.4,review=0.1` sets the delay for one ask: it is how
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

**Measured on 2026-12-07 under a burst** (fake model, 30 phones each sending a 300 KB photo at the
same instant, `relay-rs/src/bin/burst.rs`, median of three runs). The span is `asks.pre_model_us`:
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
| Question embeddings | PostgreSQL + pgvector | `vector(384)`, HNSW cosine index | same |
| Question photos | RustFS (S3 API), bucket `askrelay` | `sessions/{session_id}/{ask_id}-{page}.jpg`, ≤ 2048 px | same, deleted with the session |
| Signing secret | relay `.env` | string | until rotated |
| Relay tokens | phone Keychain | string | until revoked |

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

  users {
    uuid id PK
    text name UK
    int token_version
    timestamptz revoked_at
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

The schema is `relay/migrations/001_init.sql`. Points worth knowing:

* `asks.client_id` is unique: it is the idempotency key.
* `asks.pre_model_us` (`002_pre_model.sql`): request headers in → model call starts, in
  microseconds. `overhead_ms` starts at the handler, after the upload is parsed.
* `questions.user_id` and `questions.session_id` are denormalised so search and practice filter
  without joins.
* `questions.choices` is `[{label, text, key_error}]`. `questions.answer` is the choice label for
  `mcq` and the filling text for `blank`.
* `questions.embedding vector(384)` has an HNSW cosine index and is filled in the background.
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
(rows cascade) and removes their photos from S3. `--session <uuid>` deletes one session right away.

---

## 6. Connectors and API contract

### 6.1 Connector matrix

| # | From → to | Protocol | Auth | Payload | Timeout / retry | On failure |
|---|---|---|---|---|---|---|
| C1 | App → relay | HTTP/1.1. LAN: `http://<host>.local:8000` (Mac) or `http://<address>:8010` (iPad). Remote or shared Wi-Fi: HTTPS through Tailscale. | `Authorization: Bearer <user token>` | JSON; `multipart/form-data` up; SSE down for asks | request timeout = deadline + grace + 10 s; 3 attempts with the same `Idempotency-Key` on network errors | Retry banner. The result can be recovered through `GET /v1/sessions/{id}`. |
| C2 | Relay → Anthropic | HTTPS, Messages API streaming: `reqwest` in the Rust relay, the `anthropic` SDK in the Python relay | `ANTHROPIC_API_KEY` (relay only) | base64 JPEG blocks + text, `output_config` | connect 5 s; cancelled at deadline + grace; one attempt (Rust), SDK `max_retries=1` (Python) | `llm_calls` row, ask `failed`, shown on the card |
| C3 | Python relay → OpenAI-compatible (OpenAI, OpenRouter, xAI, local agent) | HTTPS or local HTTP, chat completions streaming through the `openai` SDK | `LLM_API_KEY` | `image_url` data URIs, optional `response_format` | same as C2 | same as C2 |
| C4 | Relay → Postgres | psycopg 3 async pool (Python) and sqlx pool (Rust), up to 10 connections each, `127.0.0.1:5432`. The Rust relay holds one more for its single-writer lock. | password in `DATABASE_URL` | SQL | `statement_timeout = 5s` | 500; an ask in flight still streams its answer and is reported `failed` if it can't be stored |
| C5 | Relay → S3 (RustFS) | S3 API over HTTP, `127.0.0.1:9000` | access key + secret | JPEG objects | starts once the answer is out, never before the model call | logged; the answer is still delivered, the ask is stored without the photo |
| C6 | Python relay → embedder | in-process fastembed, in a thread | none | question text | background, best effort | embedding stays NULL, the next pass (every `EMBED_EVERY_S`) retries |
| C7 | Relay screen → Camera app → AskRelay | QR code → `askrelay://pair?url=…&token=…&name=…&kind=mac\|ipad` | token in the link | relay URL, token, name, kind | none | run `app.pair` again, or reopen Relay mode on the iPad |
| C8 | Browser → relay | HTTP, same API as the app | token from the `#t=` fragment of the pairing URL, kept in `localStorage` | JSON | none | the page asks for the token again |
| C9 | Rust relay → Python relay | HTTP/1.1, `127.0.0.1:8001`. Method, path, headers and body passed on unchanged, the reply streamed back as it arrives | the caller's own bearer token, checked by the Python relay | whatever the route carries | connect 5 s, then no limit: a proxied ask is a stream | `502 {"detail": "the Python relay does not answer at …"}`. The ask path does not depend on it. |

### 6.2 Endpoints

All endpoints except `/healthz` and `/` need the bearer token. Errors use `{"detail": "..."}`.
"Both" means the Mac relay and the iPad relay implement it. On the Mac, `relay-rs` answers
`/healthz`, `/v1/warm`, `POST /v1/sessions`, `GET /v1/sessions/{id}`, `…/end` and `…/asks` itself.
The Python relay answers the others, through it.

| Method & path | Relay | Request | Success | Errors |
|---|---|---|---|---|
| `GET /healthz` | both | none | `200 {"ok": true, "name": "…", "kind": "mac"}` | none |
| `POST /v1/warm` | both | none | `204` | 401 |
| `POST /v1/sessions` | both | `{"device_label": "iPhone 17", "subject": "culture générale", "locale": "fr-FR"}` | `201 {"session_id", "provider", "deadlines": [5,10,30,60], "default_deadline_s": 10, "profiles": {"10": "claude-opus-5-5@low", …}}` | 401, 422 |
| `POST /v1/sessions/{id}/asks` | both | multipart: `images` (1–4 JPEG), `deadline_s`, `note` (optional). Headers: `Idempotency-Key: <uuid>`, `X-Client-Prep-Ms` (optional) | `200 text/event-stream` (§6.3) | 401, 404, 409 (session ended), 413, 415, 422 |
| `GET /v1/sessions/{id}` | both | none | `200 {"session": {...}, "asks": [AskResult...]}` | 401, 404 |
| `GET /v1/sessions` | Mac | none | `200 [session summaries]` | 401 |
| `POST /v1/sessions/{id}/end` | both | none | `200 {"asks", "questions", "inside_deadline", "p50_ttfa_ms", "cost_usd"}` | 401, 404 |
| `GET /v1/questions` | Mac | none | `200 [Question + created_at]`, newest first (the history tab) | 401 |
| `GET /v1/search?q=…&k=5` | Mac | none | `200 [{"id", "question_text", "answer", "answer_text", "similarity", "created_at"}]` | 401, 422 |
| `GET /v1/practice/next?lang=fr\|en\|any&kind=mcq\|blank\|any` | Mac | none | `200 {"question": {"id", "kind", "lang", "question_text", "choices": [{"label", "text"}]}, "stats": {...}}`, or `"question": null` | 401 |
| `POST /v1/practice/attempts` | Mac | `{"question_id", "given", "elapsed_ms", "deadline_s"}` | `200 {"correct", "answer", "answer_text", "explanation", "key_error", "stats": {...}}` | 401, 404 |
| `GET /v1/questions/{id}/image` | Mac | none | `200 image/jpeg` | 401, 404 |
| `GET /` | Mac | none | the practice web page | none |

### 6.3 The ask stream

Each event is two lines, `event: <name>` and `data: <one line of JSON>`, then a blank line.

| Event | When | Data |
|---|---|---|
| `accepted` | the ask passed validation and the model call is starting | `{"ask_id", "deadline_s", "model"}` |
| `answer` | the model finished the `answers` array | `{"answers": [{"index": 1, "answer": "B", "confidence": 0.93}], "ttfa_ms": 2840, "late": false}` |
| `timeout` | the deadline passed with no answer yet | `{"deadline_s": 10}` |
| `review` | the model finished | `{"questions": [Question...], "issues": []}` |
| `done` | the result is stored (always the last event) | `AskResult` without `questions` |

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
(no answer by deadline + grace, or a provider error; the reason is in `issues`). A replayed ask
sends the same events again from storage.

### 6.4 Smoke test with curl

```bash
cd relay && uv run python -m app.pair --name me --print-token   # prints the token only
export R=http://localhost:8000 T=<token>
SID=$(curl -s -X POST $R/v1/sessions -H "Authorization: Bearer $T" \
      -H 'Content-Type: application/json' -d '{"device_label":"curl"}' | jq -r .session_id)
curl -N -X POST $R/v1/sessions/$SID/asks -H "Authorization: Bearer $T" \
     -H "Idempotency-Key: $(uuidgen)" -F deadline_s=10 -F images=@question.jpg
```

---

## 7. Practice web page

Served by the Mac relay at `/` as one HTML file with plain JavaScript. It works in Safari on the
iPad and on the Mac. `app.pair` prints its URL with the token in the fragment (`/#t=…`). A fragment
is never sent to the server or written to its logs. Opened without a token, the page shows the
command that prints one, and a field that takes the token or that URL.

* **Practice:** one past question at a time, shown the way it was asked: a QCM with its choices
  (usually four), or a sentence with a blank to fill in. The countdown uses the same 5 / 10 / 30 /
  60 s choices. Filters: French, English, or both; QCM, blank, or both.
* **After answering:** right or wrong, the correct answer, and the short explanation. After a
  wrong choice, only the key-error phrase for that choice. Running out of time counts as wrong.
* **Which question comes next:** never-practised first, then the ones last answered wrong, then
  the least practised.
* **Checking a blank:** case, accents, punctuation and surrounding spaces are ignored, and any
  entry of `accepted` also counts.
  `ponytail: naive normalised match; upgrade to embedding similarity or an LLM grader if correct answers get rejected.`
* **History and search:** past questions with their answers, and semantic search across them.
* **Languages:** the page's own text is in French or English (from the browser, with a toggle).

---

## 8. Security, privacy, compliance

* **Fail closed:** the relay exits at startup if `RELAY_SECRET` is missing or shorter than 32
  characters. Every route except `/healthz` and the static page needs a valid signed token. The
  Rust relay also exits if another one holds the database, if a migration is missing, or if
  `LLM_PROVIDER=anthropic` has no key.
* **Users:** `app.pair --name <name>` creates the user and prints the QR code. The same QR pairs
  all of that user's devices. `app.pair --revoke <name>` bumps `token_version`, which invalidates
  the old token everywhere. A user only sees their own sessions, questions and attempts
  (unless `PRACTICE_SCOPE=all`, which shares questions for practice only).
* **Network:** Postgres, the S3 store and the Python relay bind to `127.0.0.1`: only the Rust relay listens on the network. Never port-forward the relay on a router.
  Plain HTTP is for a trusted home Wi-Fi only. On school, office or public Wi-Fi use Tailscale:
  traffic is encrypted, and those networks often block device-to-device traffic anyway.
  `tailscale serve --bg 8000` gives `https://<mac>.<tailnet>.ts.net`. Set `PUBLIC_URL` to it and re-pair.
* **Secrets:** LLM keys live only in the relay's `.env` (git-ignored), or in the iPad's Keychain
  in Relay mode. A phone stores only its relay tokens, in the Keychain.
* **Photos:** the phone re-encodes every frame, so there is no EXIF or GPS data. Photos live in
  the local S3 store and are purged after `RETENTION_DAYS`.
* **Providers:** photos go to the configured LLM provider. Check its retention settings. A local
  agent keeps everything on the Mac, but note that an agent such as Hermes has tools (terminal,
  files): only point the relay at an agent you trust with the photos you take.
* **Logs:** one line per ask (`user, ask, deadline, model, status, ttfa_ms, total_ms`).
  Never images, question text, answers or tokens. A test reads each relay's log after an ask and
  looks for all of them.
* **Pairing link:** custom URL schemes can in theory be claimed by another app. That's acceptable
  for a personal setup: revoke and re-pair if in doubt.

---

## 9. Operations

```bash
# Every line is run from the repository root.

# One-time setup
cp .env.example .env                                  # set RELAY_SECRET and ANTHROPIC_API_KEY
docker compose up -d                                  # Postgres + pgvector, RustFS (S3)
(cd relay && uv sync)
(cd relay-rs && cargo build --release)

# Run, each in its own terminal. The Python relay first: it applies the migrations.
(cd relay && uv run uvicorn app.main:app --host 127.0.0.1 --port 8001)
HOST=0.0.0.0 caffeinate -i relay-rs/target/release/relay-rs      # the front door, port 8000. caffeinate keeps the Mac awake.

# Add a user and pair a device (scan the QR with the iPhone Camera app)
(cd relay && uv run python -m app.pair --name alice)

# Tests (fake LLM, test database and bucket). Build relay-rs first: pytest starts both relays.
(cd relay-rs && cargo test --release)
(cd relay && uv run pytest -q)

# Retention
(cd relay && uv run python -m app.purge)
```

**Backups:** `docker compose exec db pg_dump -U askrelay askrelay | gzip > backup-$(date +%F).sql.gz`,
plus the `s3data` volume.

**The way back.** Set `ASKS_VIA=python` in `.env` and restart `relay-rs`: it then passes every
request to the Python relay, which answers the asks as it did before. Or stop `relay-rs` and run
the Python relay alone on port 8000. Never both doors at once: a Python relay reachable by phones
beside a `relay-rs` on the same database would write asks the Rust relay does not know about.

---

## 10. Testing strategy

| Layer | What | How |
|---|---|---|
| Relay API | auth (missing, forged, revoked token); session; ask → `accepted`, `answer`, `review`, `done` with rows in `asks`, `llm_calls`, `questions` and the photo in S3; **retry with the same key → same `ask_id`, one `llm_calls` row**; two identical requests at once → one model call; slow model → `timeout` then a `late` answer; ended session → 409; 5 images → 422; 9 MB → 413; PNG → 415; a user can't read another user's session | `relay/tests/test_api.py`, `LLM_PROVIDER=fake`, database `askrelay_test`, bucket `askrelay-test` |
| Contract, three runs | the same ten tests through HTTP only, then Postgres and the photo store: auth fails closed; events in order with rows and photo stored; **events reach the client as they happen** (arrival times on the wire); replay; two at once; timeout then late; hard cap; 422 / 413 / 415 / 404 / 409; users cannot see each other | `relay/tests/test_contract.py`: against the Python relay, the Rust relay, and the Rust relay as a proxy in front of Python (`ASKS_VIA=python`), each started as a subprocess |
| Rust relay, process level | no database round trip before the model call; a second relay on the same database refuses to start; `kill -9` mid-ask then retry keeps the `ask_id`; 100,000 stored asks load in under a second. With the Python relay behind it: the web page, history, photos, practice and search through the Rust relay; a question stored by Rust is embedded by Python; with Python down the rest returns 502 and asks still answer; asks for a provider without a Rust client go to Python; a configuration that cannot work is refused | `relay/tests/test_relay_rs.py`; unit tests with `cargo test` |
| Claude, both relays | a local stand-in for the Messages API. The Rust request equals the SDK's request. Answers before reviews; usage and cost stored; a refusal, a reply cut by `max_tokens`, a reply that is not JSON, an error event after the answers, 429, 400, 529, a dropped connection, a silent provider cut at the hard cap, another model serving the reply; warm-up; logs without content | `relay/tests/test_claude.py`. No real call, nothing billed. |
| LLM layer | the answer scanner on partial JSON and on the cases of `shared/scanner_cases.json`, which the Rust unit tests read too; profile parsing; Anthropic request shape (no sampling parameters, schema present, thinking off only for `@off`, no fallbacks for Haiku); refusal → `refused` | the same file, with the SDK client stubbed |
| Practice and search | next question excludes the answer; grading of QCM and blank (accents, case, `accepted`); stats; search returns the matching question | the same file, `EMBED_MODEL=fake` |
| Live smoke | a real model on real photos, per deadline | the curl in §6.4. It costs money: run it deliberately. |
| iOS units | SSE reader, multipart builder, DTO decoding, the answer scanner, the embedded server's HTTP parser | Swift Testing target `AskRelayTests` |
| iOS in the simulator | pairing through `simctl openurl`, demo question → answer and review against the Mac relay with the fake model; the same against the iPad relay in a second simulator | scripted taps and screenshots |
| iOS on a device | camera, real network, airplane mode in the middle of an ask → retry → no duplicate, speech, Relay mode on a real iPad | manual checklist |
| Answer quality and speed | 20–30 photographed questions with known answers, French and English, QCM and blank, each deadline | `evals/` plus a script reporting accuracy, p50 / p95 time to answer and cost per profile |

---

## 11. Build phases

| Phase | Deliverable | State on 2026-11-19 |
|---|---|---|
| **0. Foundation** | compose (Postgres, RustFS), schema, migration runner, users and signed tokens, sessions | Built. Tested. |
| **1. Ask stream** | SSE ask path, flights and replay, deadlines, fake backend, S3 writes beside the call | Built. Tested: retry and two-at-once make one model call, timeout then late answer, hard cap. |
| **2. LLM backends** | Anthropic (profiles, structured output, fallbacks, refusals), OpenAI-compatible (OpenAI, OpenRouter, xAI, agent), warm-up | Built. Request shapes and stream handling tested with stubs. **Never run against a real model.** |
| **3. Memory and practice** | embeddings, search, practice API, web page, purge | Built. Tested, and checked in a browser. The real multilingual model finds a French question from an English query (similarity 0.95). |
| **4. iOS Scanner** | Xcode project, pairing, relay list, camera, ask stream, countdown, cards, speech | Built, no compiler warnings. Checked in the iPhone simulator against the Mac relay. **Camera, speech and real Wi-Fi are not checked on a device.** |
| **5. iPad Relay mode** | embedded server, Swift model client, local history, QR | Built. Checked in an iPad simulator with curl and with the iPhone simulator. **The Swift calls to Claude and to OpenAI-compatible providers have never run against a real provider.** |
| **6. Hardening** | Tailscale setup, eval set, then only what the data asks for (hedging, semantic cache) | Not started. |
| **7. Rust ask path** | under 10 ms from request in to model call when 30 phones tap at once: the ask path in Rust, no database round trip before the model call (single writer, keys in memory), the photo upload after the answer, a load generator, one contract suite for both relays, a Claude client, the Python relay behind a proxy | **Done on 2026-12-07** ([BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md)). The Rust relay is the front door on port 8000 and the Python relay runs behind it. With the fake model it holds 2.5 ms median and 8.6 ms p95 at 30 phones (the 10 ms goal at p99 is missed by 0.4 ms), and 1,000 retried taps made no second model call. Against a stand-in provider its Claude client sends the request the SDK sends, and handles refusals, cut replies and provider errors as the Python relay does. **Never run against a real model.** For a relay hosted on several instances, see [BUILD_PLAN_MULTIPROCESS.md](BUILD_PLAN_MULTIPROCESS.md). |

**Test suites on 2026-12-07:** `relay/tests` 88 passed (`test_api.py` 22, `test_contract.py` 10 in
each of its three runs, `test_relay_rs.py` 7, `test_claude.py` 29). `relay-rs` 12 unit tests, clippy
clean. `ios/AskRelayTests` 10 passed, and no Swift file has changed since 2026-11-19.

**What to do next, in order:**
1. Put a real key in `.env` (`LLM_PROVIDER=anthropic`, `ANTHROPIC_API_KEY`) and run the smoke test of
   §6.4 once per deadline. This is the first real check of the Claude request and of the time to answer.
   It goes through the Rust relay. Run it once more with `ASKS_VIA=python`: the answers should not differ.
2. Run the app on a real iPhone (pick your team in Signing & Capabilities) and go through the
   device rows of §10.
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
| Duplicate charges on retry | Idempotency-Key + `asks.client_id unique` + in-flight map. In the Rust relay: one writer, enforced by a lock, and every key in memory. |
| Three implementations drift apart (Python, Rust, Swift) | Shared prompt and schema files, one contract (§6). One black-box suite runs against the Python and the Rust relay, and a stand-in provider compares their Claude requests. The Swift relay has its own contract tests. |
| The Rust front door misbehaves | `ASKS_VIA=python`, or the Python relay alone on port 8000 (§9) |
| The Python relay is down | Asks still answer. Practice, search and history return 502 until it is back, and the questions stored meanwhile are embedded once it is. |
| The Mac sleeps during a load measurement | It gives wrong numbers and no error (it happened: a 65 ms p95). `caffeinate -is` around `burst`; `pmset -g log` tells whether it slept. |
