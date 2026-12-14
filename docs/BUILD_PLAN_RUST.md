# AskRelay: Build Plan, Rust ask path

Hold 10 ms between "request in" and "model call starts" when a class of 30 taps at once.
This file is the script for the recorded task and the engineering plan behind it.

| | |
|---|---|
| Status | **All six phases executed on 2026-12-07**: the results are under each phase in §5. The Rust relay is the front door on port 8000. No real model has been called. The plan itself was written on 2026-12-06 from measurements of the code and of a Rust spike (§1). |
| Parent | [BUILD_PLAN.md](BUILD_PLAN.md), row 7 of §11. |
| Supersedes | [BUILD_PLAN_MULTIPROCESS.md](BUILD_PLAN_MULTIPROCESS.md) as the recording plan. Its claim, lease and fencing design stays valid for a relay hosted on several instances. |
| Recorded in | A JetBrains IDE with Rust and Python support: CLion with the Rust plugin, or IntelliJ IDEA Ultimate with the Rust and Python plugins. Docker Desktop for Postgres and the S3 store. |
| Files | On 2026-12-13 `relay/` became `relay-py/`, and the long files named below were split: `ask.rs` is `relay-rs/src/ask/`, `llm.rs` is `llm/`, `bin/burst.rs` is `bin/burst/`; `main.py` is `relay-py/app/main.py`, `routes/` and `asks/`, `store.py` is `store/`, `photos.py` and `embeddings.py`, `llm.py` is `llm/`. Line numbers below are those of the day they were written. |
| Cost | $0. Every run uses the fake model, database `askrelay_test`, bucket `askrelay-test`. |
| Recording | **Phases 0 to 3, about 5 h 25 min.** Every measured decision, ending with the target met on the fake model. |
| After the recording | Phases 4 and 5, about 2 h 20 min: the Claude client, the reverse proxy, the switch-over. Not named in the form. Already built: tag `baseline-before-rust` is the code as it was before any of this, the place to start a recording from. |
| Form answers | Appendix A, ready to paste. §6 maps every promise in them to the step that shows it. |

---

## 0. The question and the answer

**Is 10 ms possible in Python?** For one ask at a time, at the median, yes: it does 5 ms today.
For 30 phones at once, no. And a Rust rewrite alone does not get there either. Three things
have to hold together, and each one alone fails:

1. **Rust** for the ask path. One process then uses every core, and the interpreter stops
   serialising 30 uploads.
2. **No database round trip before the model call.** That round trip is the tail in both languages.
3. **The photo upload starts after the answer**, not beside the model call.

Is it worth it? The gap is tens of milliseconds on answers that take seconds. This plan is
justified by the written 10 ms budget and by what it removes from the critical path, not by a
speed-up one user would notice.

---

## 1. What was measured on 2026-12-06

Setup: this Mac (Apple M3, 4 performance + 4 efficiency cores), Postgres 17.12 and RustFS in
Docker Desktop, fake model answering in 60 ms, one 300 KB photo per ask, loopback. The
repository was not modified: the Python relay was wrapped from outside, the Rust spike lives in
a scratch folder. Span: **request headers in → model call starts**. 360 asks per run.

**These numbers are why the plan looks the way it does. They are not the result.** Phases 1 to 3
measure all of it again on camera.

### 30 phones at once (ms)

| Candidate | p50 | p95 | p99 | Runs |
|---|---|---|---|---|
| Python as it is | 20–26 | 41–95 | 50–100 | 4 |
| Python, photo upload after the answer | 17–18 | 37–65 | 67–88 | 2 |
| Python, hand-written ASGI handler, no upload, database check kept | 10–12 | 18–19 | 22–26 | 2 |
| Python, same, **no database check at all** | 7–8 | 11–14 | 13–16 | 4 |
| Python × 4 processes, same, no check (not a working relay) | 2–4 | 7–12 | 11–31 | 2 |
| **Rust, same design as Python** (one database round trip) | 8–12 | 20–23 | 24–35 | 4 |
| Rust, check in memory, photo upload **beside** the call | 11–15 | 37–41 | 48–66 | 2 |
| **Rust, check in memory, upload after the answer or none** | 2–3 | 5–8 | 6–12 | 4 |

### One ask at a time, at least 1 s idle before each (ms)

| Candidate | p50 | p95 | p99 |
|---|---|---|---|
| Python as it is | 5.3 | 9.1 | 16.9 |
| Rust, one database round trip | 4.0 | 9.1 | 18.2 |
| Rust, check in memory | 0.4 | 1.0 | 2.9 |

### The database round trip on its own (fast client, no relay, ms)

| Condition | p50 | p95 | p99 |
|---|---|---|---|
| back to back, as a benchmark loop runs it | 0.36 | 0.67 | 2.5 |
| after 1 s of idle, the normal state between quiz questions | 4.4 | 6.9 | 13.8 |
| 30 at once, after 1 s of idle | 6.8 | 22 | 131 |
| same query inside the container, after 1 s of idle | 1.4–2.4 | | |

### Also checked

| Check | Result |
|---|---|
| Single-writer lock (`pg_try_advisory_lock` on a dedicated connection) | a second holder is refused; it gets the lock the moment the first connection dies |
| Loading every ask key at startup | 10,668 keys in 17.5 ms, 765 sessions in 2.5 ms |
| Photo upload from Rust without an AWS SDK (Signature V4 by hand, `hmac` + `sha2`) | accepted by RustFS, photos read back with matching SHA-256 |
| The first load generator (an HTTP library, one event loop) | staggered the arrivals and understated the burst: 12–14 ms median where a parallel client shows 20–26 |
| Moving the upload in Python | helps the median, not reliably the tail |

**What follows.**

* Python's floor on one process is 7–8 ms median and 13–16 ms p99 with no database work and no
  upload. Not tested: a free-threaded Python build.
* Rust with the same design lands where tuned Python does. A single cold ask costs 4.0 ms in
  Rust and 5.3 ms in Python: the database hop, not the language.
* The round trip is 12 times dearer cold than hot. A benchmark that sends requests back to back
  never sees it.
* "Beside the call" for one ask is in front of the call for the next one. That is true of the
  upload in Rust as well: the machine's I/O path is shared.

---

## 2. Design

```
iPhone ─▶ relay-rs  :8000   Rust, one process, all cores
            ├─ native  POST /v1/sessions/{id}/asks   (fake, anthropic)
            │          POST /v1/sessions, GET /v1/sessions/{id}, POST …/end, /v1/warm, /healthz
            └─ proxy ─▶ Python relay  127.0.0.1:8001
                         practice, search, questions, images, web page, session list,
                         asks for OpenAI-compatible providers, and every ask when ASKS_VIA=python
          Postgres, S3 and shared/ are common to the Rust, Python and Swift relays
```

| Decision | How | Why |
|---|---|---|
| Only the ask path moves | `relay-rs` owns port 8000 and proxies the rest | It is the only path the budget touches. Python keeps what works. |
| No database round trip before the model call | At startup: take the single-writer lock, then load `asks.client_id` (with id, status, owner) and the sessions. Idempotency and the session check are answered from memory. | The round trip is the tail (§1). Memory is only authoritative if this process is provably the one writer and has seen every key. |
| What a key in memory means | another user's → 409; in flight → join; settled (answered, late, refused) → replay from storage; failed, or `pending` left by a dead process → run again under the same `ask_id`; unknown → new | Same outcomes as today, plus a stable `ask_id` after a crash, which today changes. |
| Fail closed | The relay exits if another relay holds the lock, if the lock connection drops, if `RELAY_SECRET` is short, or if migration 002 is missing | One writer is an invariant, so it is enforced, not assumed |
| Order of work per ask | `accepted` → model call. Beside it: the `asks` row. After the `answer` event: the photo upload. After the stream: the photos (3000 ms at most), one transaction, the key settled in memory, then `done`. | Measured: the upload beside the call costs every other ask in the burst |
| `POST /v1/warm` | also refreshes the cached user row | so an ask never pays that lookup |
| Wire contract | unchanged. No field, event or status code added. (`photos_stored` came to `done` on 2026-12-13, in both relays.) | Three implementations, one contract. No Swift file is edited. |
| Rollback | `ASKS_VIA=python` makes Rust a pure reverse proxy | the old path stays one switch away |
| Claude | `reqwest` streaming, no SDK. The request is the one the Python relay's SDK sends, field for field, and a test compares the two. Rules: CLAUDE.md, "Claude API rules". | No official Rust SDK. `shared/` stays the only prompt and schema. |
| Crates | axum, tokio, sqlx, reqwest, serde_json, hmac, sha2, hex, subtle, uuid, memchr, dotenvy | all already used in another project on this machine. S3 is signed by hand: no AWS SDK. |

Layout of `relay-rs/src/`: `main.rs` (startup), `app.rs` (shared state), `routes.rs`, `proxy.rs`,
`config.rs` (environment, profiles), `auth.rs`, `ask/` (the route, the upload form, flights, the ask
itself), `store.rs` (every SQL statement), `s3.rs`, `llm/` (fake, Claude, the answers-first scanner),
`timing.rs` (stopwatch), `bin/burst/` (load generator).

---

## 3. Targets, written before measuring

| # | Target | Measured by |
|---|---|---|
| R1 | 30 phones at once, uploads on, request in → model call: p50 ≤ 5 ms and p95 ≤ 10 ms (hard). p99 ≤ 10 ms (goal: the spike gave 6–12 ms over four runs). | `burst` + `asks.pre_model_us` |
| R2 | One cold ask: p95 ≤ 2 ms, p99 ≤ 10 ms | `burst --phones 1` |
| R3 | One model call per `Idempotency-Key`: join while running, replay after `done`, `kill -9` mid-ask then retry (same `ask_id`, one stored result), 1,000 retried taps → 0 keys with two `llm_calls` rows. A second relay on the same database refuses to start. | contract suite, `cargo test`, `burst retry` |
| R4 | 0 database round trips between request in and the model call, user cache warm | counter in `store.rs`, asserted in `cargo test` |
| R5 | One black-box contract suite passes against the Python relay and against the Rust relay. `ios/AskRelayTests` 10 passed with no Swift file edited. Python tests 19 passed plus the new ones. | `pytest`, `xcodebuild test` |
| R6 | `ASKS_VIA=python`: the same suite passes through Rust as a proxy | `pytest` |
| R7 | Startup preload ≤ 1 s for 100,000 keys | `cargo test` with generated rows |
| R8 | Every model attempt leaves an `llm_calls` row. No image, question text, answer or token in any log line. | SQL, `grep` on the log |

The recording proves R1 to R4, R7 and the contract-suite half of R5. R6, R8 and the iOS half of
R5 belong to Phases 4 and 5.

**What counts as a difference.** 360 asks per run, 3 runs per candidate, compare the median of
each percentile. A gap smaller than the spread between runs is "no difference".

---

## 4. Judgment calls and their rules

| # | Call | Candidates | Rule, fixed in advance | Depends on |
|---|---|---|---|---|
| 1 | Stay in Python or move the ask path | Python as it is · upload after the answer · hand-written ASGI handler · Rust | Stay in Python if any Python candidate gives p95 ≤ 10 ms at 30 phones. Otherwise Rust. | nothing |
| 2 | Where the check before the model call lives | **D** one database round trip, as today · **A** the same round trip with Postgres outside Docker over a unix socket · **F** in memory, single writer | A wins only at p95 ≤ 5 ms at 30 phones and p99 ≤ 5 ms cold, because a hosted database is always at least a network hop away. D wins only if it meets R1. Otherwise F. | call 1 = Rust |
| 3 | How "never a second model call" survives the check leaving the database | lock + preload · a claim row written before the model call (stateless, the superseded plan) · client epochs or time-ordered keys (contract change) | Decided by the kill tests of R3. No contract change unless the first two both fail. | call 2 = F |
| 4 | When the photo upload starts | beside the model call (today's rule) · after the `answer` event | After the answer if beside the call costs more than the run-to-run spread at p95 | Phase 1 for Python, Phase 3 for Rust |
| 5 | How much moves to Rust | the ask path for `fake` and `anthropic` · every ask · the whole relay | Only what call 1 condemns. Everything else stays in Python behind the proxy. | call 1 |

Candidate A needs `brew install postgresql@17 pgvector` and is the only unmeasured candidate.
If it is skipped, say so on camera: call 2 then has two candidates.

---

## 5. Phases

Each phase ends with every test suite green and one commit, so the IDE's diff shows what it changed.
The recording covers Phases 0 to 3. At its end the Rust relay passes the contract suite and meets
the target with the fake model, and the Python relay is still the one in service.

### Phase 0. Preflight (10 min)

1. Open the repository root in the IDE. Python interpreter `relay-py/.venv`, Cargo toolchain detected.
2. `git init` and a first commit. Nothing is pushed.
3. Docker Desktop running, then `docker compose up -d`.
4. Relay tests in the IDE's test runner: **19 passed**.
5. PostgreSQL console on `askrelay_test` (the Database tool window, or
   `docker compose exec db psql -U askrelay askrelay_test` in the built-in terminal).

### Phase 1. Measure, and give Python its best shot (85 min)

Goal: an instrument that can be trusted, and call 1 decided by numbers.

| Step | File | What |
|---|---|---|
| 1.1 | `relay-rs/Cargo.toml`, `relay-rs/src/bin/burst.rs` (new, about 150 lines) | The load generator, in Rust: N phones open a connection, wait on a barrier, then each sends one complete request over a raw socket. Multi-threaded, so the client is never the limit. Modes: `burst`, `retry` (same key again while the first ask runs), `dbhop` (the database round trip alone: back to back, after idle, 30 at once). It sets the test environment itself, starts the relay under test, and reads results from Postgres. |
| 1.2 | `relay-py/migrations/002_pre_model.sql`, `relay-py/app/main.py`, `store.py` | `asks.pre_model_us`: request headers in → model call starts, in microseconds. A pure ASGI middleware takes the first timestamp. Today's `overhead_ms` starts at [main.py:349](../relay-py/app/main.py), after the upload is parsed, and stays as it is for stored history. Not on the wire. |
| 1.3 | `relay-py/app/config.py`, `llm.py`, `.env.example` | `FAKE_TTFA_S`, `FAKE_REVIEW_S` from the environment. `llm.FAKE_TTFA_S` stays a module attribute: the existing tests patch it. |
| 1.4 | terminal | Baseline, Python as it is: 1 and 30 phones, 3 runs. Run the generator once with twice the threads: the numbers must not move. |
| 1.5 | `relay-py/app/main.py`, `tests/test_api.py` | Candidate: the `asks` row stays beside the call, the photo upload starts after the `answer` event and is awaited before `done`. Measure. Keep it (call 4): Python still answers for OpenAI-compatible providers. |
| 1.6 | `relay-py/app/main.py` | Candidate: a hand-written ASGI handler for the ask route behind a switch, no FastAPI forms, no `python-multipart`. Measure with and without the database check. This is Python's floor. Then delete it. |
| 1.7 | | Fill the table, apply the rule of call 1 out loud. |

```bash
cargo run --release --bin burst -- burst --relay python --phones 30 --runs 3
```

| Candidate | p50 | p95 | p99 | Expected from §1 |
|---|---|---|---|---|
| Python as it is | 19.5 | 32.1 | 74.3 | 20–26 / 41–95 / 50–100 |
| upload after the answer (kept) | 12.1 | 21.3 | 25.1 | 17–18 / 37–65 / 67–88 |
| hand-written handler, no upload, check kept | 10.4 | 16.1 | 19.1 | 10–12 / 18–19 / 22–26 |
| hand-written handler, no upload, no check | 5.8 | 11.1 | 13.0 | 7–8 / 11–14 / 13–16 |

**Measured on 2026-12-07**, milliseconds, median of three runs of 360 asks. Ranges over the runs:
as it is 19.5–22.0 / 28.8–33.3 / 60.5–80.2; upload after the answer 11.1–13.3 / 20.6–27.2 / 22.1–38.2;
hand-written with the check 6.6–13.2 / 12.6–25.6 / 14.4–27.1; hand-written without it 5.7–6.5 /
10.9–12.5 / 11.5–17.2. One phone at a time, as it is: 5.4 / 16.8 / 19.6. The generator is not the
limit: 16 threads instead of 8 give 20.4 / 31.6 against 19.5 / 32.1.

**Call 1: Rust.** No Python candidate reaches p95 ≤ 10 ms. The closest, 11.1 ms, does no
idempotency check and stores no photo. Moving the upload after the answer is kept: it took the
median from 19.5 to 12.1 ms and the p99 from 74 to 25 ms, more than the probe of §1 suggested.
The hand-written handler was measured from a wrapper outside the repository and is not kept.

Done when: the table is filled from three runs each and call 1 is decided.
Produces: the generator and the metric every later phase uses, and Python's floor.

### Phase 2. The ask path in Rust, same design as Python (145 min)

Goal: a second implementation held to the same contract, then the finding that the language
alone is not enough. Uses the generator and the metric from Phase 1.

| Step | File | What |
|---|---|---|
| 2.1 | `relay-py/tests/test_contract.py` (new) | The black-box suite: `pytest` + `httpx` against a relay started as a subprocess, parametrised by `python` or `rust`. Ported from `test_api.py`: auth fails closed, events in order with rows and photo stored, retry replays with one `llm_calls` row, two requests at once share one call, slow model → `timeout` then `late`, no reply before the cap → `failed`, 422 / 413 / 415 / 404 / 409, users cannot see each other. Green on Python first. |
| 2.2 | `relay-rs/src/config.rs` | `.env` through `dotenvy`. Exits if `RELAY_SECRET` is shorter than 32 characters. Deadline profiles `model@effort[+fast]` with the test vectors of `test_profiles_and_anthropic_request_shape` and of the Swift test `deadlineProfilesMatchTheMacRelay`. |
| 2.3 | `relay-rs/src/auth.rs` | Bearer token, HMAC compared in constant time, 30-second user cache. Anything unexpected is a 401. |
| 2.4 | `relay-rs/src/ask.rs` | Multipart split in memory with `memchr` (no copy of the photos), the same validation and status codes. A flight keeps its events and wakes joiners. Deadline watcher, `timeout`, `late`, the cap at deadline + grace. |
| 2.5 | `relay-rs/src/llm.rs` | The fake model with the same canned questions and delays. |
| 2.6 | `relay-rs/src/store.rs`, `s3.rs` | Every SQL statement: the pre-model check exactly as [`precheck`](../relay-py/app/store/asks.py) does it, the pending row, the result transaction, the read for replay, session create / get / end. The photo upload: Signature V4 by hand with `hmac` and `sha2`, no AWS SDK, started beside the call as Python does today, with a test that reads the object back from RustFS. |
| 2.7 | `relay-rs/src/main.rs` | Router, the event stream, `/healthz`, `/v1/warm`. Exits if migration 002 is not applied. |
| 2.8 | terminal | Contract suite green on Rust. `cargo clippy -- -D warnings` clean. |
| 2.9 | terminal | Measure Rust with the generator. Expected: 8–12 / 20–23 / 24–35 at 30 phones, 4.0 ms for one cold ask against Python's 5.3. **The rewrite alone misses the target.** |

Done when: one suite is green on both relays and the Rust row is in the table.
Produces: `relay-rs`, the contract suite, and the question Phase 3 answers.

**Measured on 2026-12-07**, median of three runs (p50 / p95 / p99, ms). The contract suite passes
on both relays: 9 tests each. Rust with the same design as Python, at 30 phones:

| Rust, one database round trip before the model call | p50 | p95 | p99 |
|---|---|---|---|
| photo upload beside the call | 20.1 | 41.3 | 44.2 |
| photo upload after the answer | 8.1 | 15.3 | 21.4 |
| one phone at a time, upload after the answer | 3.5 | 5.5 | 9.9 |

With the same design the rewrite is no faster than Python (19.5 / 32.1 / 74.3 as it was, 12.1 /
21.3 / 25.1 with the upload moved). **The rewrite alone misses the target.**

### Phase 3. What still stands in front of the model call (85 min)

Uses the Rust relay from Phase 2 and the generator from Phase 1.

| Step | File | What |
|---|---|---|
| 3.1 | terminal, PostgreSQL console | `burst dbhop`: the round trip alone, back to back, after 1 s of idle, 30 at once. `EXPLAIN (ANALYZE, BUFFERS)` shows the query itself takes microseconds: the cost is the hop. |
| 3.2 | `relay-rs/src/ask.rs`, `store.rs` | The three placements behind one switch that lives only in this phase: **D** as built, **A** `DATABASE_URL` pointing at a Postgres outside Docker over a unix socket, **F** the check answered from memory. Time each at 1 and 30 phones. Call 2. |
| 3.3 | `relay-rs/src/ask.rs` | The photo upload, timed beside the call (as built) and after the `answer` event. Call 4. |
| 3.4 | `relay-rs/src/main.rs`, `store.rs` | Build F. A dedicated connection takes `pg_try_advisory_lock`: refused → exit. A task watches that connection: lost → exit. Then load every ask key with its id, status and owner, and every session. |
| 3.5 | `relay-rs/src/ask.rs` | The check from memory: in flight → join, stored → replay, `pending` from a dead process → run again under the same `ask_id`, unknown → new. A session unknown to memory costs one lookup, once. `/v1/warm` refreshes the user row. |
| 3.6 | `relay-py/tests/test_relay_rs.py` | Zero database calls before the model (a counter in `store.rs`). `kill -9` mid-ask then retry: same `ask_id`, one stored result. Retry after `done`: replay. A second relay on the same database: refuses to start. Preload of 100,000 generated keys under 1 s. Call 3. |
| 3.7 | `relay-rs/src/ask.rs` | Delete the losing placements and the switch. |
| 3.8 | terminal | R1 and R2 with uploads on, 3 runs. `burst retry` with 1,000 taps. |
| 3.9 | `docs/BUILD_PLAN.md`, `CLAUDE.md` | The Rust relay in the layout and commands, the measured tables, its rules (no database round trip before the model call, the upload after the answer, one writer enforced by a lock), and its status: it passes the contract suite and meets the target with the fake model, and is not in service yet. |

| Placement of the check | p50 / p95 / p99 at 30 phones | one cold ask, p99 | relay stays stateless | Expected from §1 |
|---|---|---|---|---|
| D. database, via Docker Desktop | 8.1 / 15.3 / 21.4 | 9.9 | yes | 8–12 / 20–23 / 24–35 |
| A. database, native, unix socket | not measured | | yes | not measured |
| F. memory, single writer | 2.4 / 8.4 / 11.8 | 0.8 | no | 2–3 / 5–8 / 6–12 |

Done when: R1 to R4 and R7 are met with the fake model, and the losing code is gone.
Produces: the design the real model client is built on.

**Measured on 2026-12-07** (median of three runs unless said otherwise, ms).

| Step | Result |
|---|---|
| 3.1 the round trip alone | back to back 0.33 / 0.49 / 2.08. After 1 s of idle 4.98 / 8.30 / 9.82. 30 at once after idle 6.35 / 9.46 / 9.93. The query itself runs in 0.13 ms on two index scans: the cost is the hop. |
| 3.2 call 2 | **F.** D misses R1 (p95 15.3). A was not measured: it needs a Postgres installed outside Docker, which was not done. |
| 3.3 call 4 | **After the answer.** With F, beside the call gives 3.4 / 13.6 / 20.6 against 2.4 / 8.4 / 11.8. With D it was 20.1 / 41.3 / 44.2 against 8.1 / 15.3 / 21.4, and in Python 19.5 / 32.1 / 74.3 against 12.1 / 21.3 / 25.1. |
| 3.6 call 3 | **Lock + preload.** `kill -9` mid-ask then retry: same `ask_id`, one stored result, one `llm_calls` row. A second relay on the same database exits with code 1. A session the relay has not seen costs one lookup, once. |
| An experiment that lost | a 1 MB receive buffer for the uploads: 2.7 / 13.6 / 18.0 against 2.3 / 7.9 / 10.5 over four runs each. Removed. |

| Target | Result | Met |
|---|---|---|
| R1, 30 phones, uploads on | nine runs: p50 2.0–2.7 (median 2.3), p95 4.8–14.4 (median 7.9, eight of nine under 10), p99 7.9–19.0 (median 10.5) | p50 and p95: yes. p99 goal: no, by about half a millisecond at the median. |
| R2, one cold ask | 0.7 / 0.8 / 4.1 | yes |
| R3, one model call per key | 1,000 taps each sent again mid-ask: 1,000 model calls, no key with two, no disagreement on `ask_id`. Join, replay, kill and second-relay tests pass. | yes |
| R4, no round trip before the model call | `db_before_model=0` in the relay's log line, asserted in `test_relay_rs.py` | yes |
| R5, contract half | 9 contract tests pass on each relay | yes |
| R7, startup | 110,261 asks and 786 sessions loaded in 70 ms | yes |

What is left of the tail is the uploads themselves: the handler's own part is 0 ms at the median and
1 to 4 ms at p99. The rest is thirty 300 KB bodies arriving on eight cores at the same instant.

The process-level checks live in `relay-py/tests/test_relay_rs.py`, not in `relay-rs/tests/`: the
Python harness already starts relays, reads Postgres and parses the stream.

**The recording ends here.** Phases 4 and 5 put the Rust relay in service.

### Phase 4. Real asks (95 min, after the recording)

Uses the design from Phase 3. Nothing here can be run against a real model for free, so every
piece is pinned by a test.

| Step | File | What |
|---|---|---|
| 4.1 | `shared/scanner_cases.json` (new), `relay-rs/src/llm.rs`, `relay-py/tests/test_api.py` | The answers-first scanner in Rust, with test vectors shared by the Python and Rust tests: partial JSON, a bracket inside a string, code fences, `reviews` before `answers`. |
| 4.2 | `relay-rs/src/llm.rs` | Claude request builder, pure. Tests mirror `test_profiles_and_anthropic_request_shape` and the Swift test `claudeRequestFollowsTheApiRules`: effort always sent, the schema from `shared/`, no sampling parameter, thinking disabled only for `@off`, no fallbacks on Haiku 5.5, no prefill. |
| 4.3 | `relay-rs/src/llm.rs` | The stream: text deltas into the scanner, `stop_reason` read before content (`refusal` → `refused`, `max_tokens` → `failed`), usage, the model that served. Errors by HTTP status and error type, never by matching message text. One `llm_calls` row for every attempt. |
| 4.4 | `relay-rs/src/main.rs`, `relay-py/app/main.py` | Reverse proxy to the Python relay for every other route, streaming. With `ASKS_VIA=python`, or a provider that only has a Python client, the Rust relay answers nothing itself: it keeps the writer lock and passes every request on. The Python relay embeds the questions the Rust relay stored. |
| 4.5 | `relay-rs/src/ask.rs` | One log line per ask: user, ask, deadline, model, status, timings. Nothing else. |
| 4.6 | terminal | Contract suite green on Rust and through `ASKS_VIA=python` (R6). `grep` the log for R8. |

Done when: `cargo test` and the contract suite are green, and R6 and R8 hold.

**Executed on 2026-12-07.** No real model was called: a local server stands in for the Messages
API (`relay-py/tests/test_claude.py`), and both relays are run against it.

| Step | Result |
|---|---|
| 4.1 scanner | 16 cases in `shared/scanner_cases.json`. The Python and the Rust scanner agree on each, and on every prefix of each: nothing yet, or the final answers, never a part of them. |
| 4.2 request | The body the Rust relay sends equals, as JSON, the body the official SDK (2.10.0) sends for the Python relay, on a 5 s ask (Haiku, thinking off, no fallback) and on a 10 s ask (Opus, two pages, a note, fallbacks). Same `anthropic-version` (`2026-10-21`), same beta header. |
| A bug that would not have failed loudly | `serde_json` sorts object keys. The schema would have gone out in alphabetical order, so the model would have been told to write `accepted` and `answer_text` before `question_text`. The API accepts it. Fixed with the `preserve_order` feature, and a test compares the order with the file in `shared/`. |
| 4.3 stream | The stream is read by a small state machine, fed one event at a time, so whole streams are replayed in unit tests. Against the stand-in provider, both relays give the same result and leave one `llm_calls` row for: a refusal, a reply cut by `max_tokens`, a reply that is not JSON, an error event after the answers, 429, 400, 529, a dropped connection, a provider that goes silent (cut at the hard cap), and another model serving the reply. |
| 4.4 proxy | The contract suite now runs three times: Python, Rust, and Rust as a pure proxy in front of Python (`ASKS_VIA=python`). A new contract test reads arrival times on the wire: `accepted` at once, `answer` a second before `review`. A proxy that buffers its reply passes the other 27 tests and fails this one. |
| 4.5 log | One line per ask since Phase 3. A test reads each relay's log after an ask and finds no key, token, note, subject, question text, answer or photo bytes. |
| 4.6 | R6: 10 contract tests pass through the proxy. R8: one `llm_calls` row for every attempt above, and the log test. |

One thing was built differently from the step as first written: a proxied key is **not** remembered
in memory. The routing is fixed at startup, so for one run every ask is the Rust relay's or every
ask is Python's, and a restart loads every key again. In proxy mode the Rust relay still takes the
writer lock: a second Rust relay answering asks itself cannot start beside it.

Known limits of the Rust client, each marked in the code:

| Limit | Way out |
|---|---|
| One attempt per ask. The SDK's single retry on 429 and 5xx is not ported. | Add it if `llm_calls` shows the provider failing often enough to matter inside a deadline. |
| HTTP/1.1 to the provider: one connection per ask in flight, as in Python. A burst of 30 opens up to 30 connections the first time. | HTTP/2 would carry a burst on one warm connection. Not measured: it needs the real API. |
| Credentials: `ANTHROPIC_API_KEY` in `.env` only. | A sign-in the SDK understands and this client does not: `ASKS_VIA=python`. |
| Cost after a fallback in mid-stream counts only the attempt that served. | Read `usage.iterations`. Python has the same limit. |
| The front door is not enforced on the Python relay: a process on this Mac can post an ask straight to port 8001. | The Python relay listens on 127.0.0.1 only. Refuse asks without the proxy's mark if that is ever not enough. |

Seen while comparing the three clients, and left alone (no Swift file is edited by this plan): the
iPad relay sends `anthropic-version: 2023-06-01`, the Mac relays send `2026-10-21`.

### Phase 5. Switch-over and proof (45 min, after the recording)

The same generator, suite and kill tests, now as acceptance against §3.

1. Rust on `:8000`, Python on `127.0.0.1:8001`. `.claude/launch.json` and the commands in CLAUDE.md and README follow.
2. Every suite: `pytest` (19 + new, contract suite twice), `cargo test`, `cargo clippy`.
3. `xcodebuild test` from the built-in terminal: 10 passed, no Swift file in the diff (R5).
4. `burst`: 1 and 30 phones, 3 runs, uploads on → R1, R2. `burst retry`, 1,000 taps → R3.
5. Kill the relay mid-ask, start it again, retry: the stored `ask_id` is the one the phone was told.
6. iOS Simulator: the unchanged app, already paired with port 8000, fake model at 4 s. Tap Ask, kill
   `relay-rs`, start it again. The app retries by itself and shows one answer.
7. Docs. BUILD_PLAN: §1.1 diagram, §1.3 new decision rows, §2 layout, §4, §4.6 measured tables,
   §5.3, §10, §11, §12. CLAUDE.md: layout, commands, Rust conventions, and three invariants
   reworded: no database round trip before the model call; the photo upload starts after the
   answer; one writer, enforced by a lock.
8. Say what is still not verified: no real model has ever been called, in Python, Swift or Rust;
   nothing on a physical device; no hosted runtime.

**Executed on 2026-12-07.**

| Step | Result |
|---|---|
| 1 switch | `relay-rs` on port 8000, the Python relay on 127.0.0.1:8001, in README, CLAUDE.md, BUILD_PLAN §9 and `.claude/launch.json` (`relay`, `relay-python`). Started that way on the development database: the lock taken, 9 asks and 7 sessions loaded in 15 ms, and the practice page, its history and its photos served through port 8000. |
| 2 suites | `relay-py/tests` 88 passed: 22 in process, 10 contract tests in each of three runs, 7 process tests, 29 against the stand-in provider. `relay-rs` 12 unit tests, clippy clean. |
| 3 iOS | 10 passed. No Swift file differs from the baseline commit. |
| 4 load | In the table below. |
| 5 kill | `kill -9` mid-ask, restart, retry with the same key: the same `ask_id`, one stored result, one `llm_calls` row (`test_relay_rs.py`). |
| 6 Simulator | The unchanged app, already paired with port 8000, fake model at 4 s, the relay under a loop that starts it again when it dies. Tap Ask; one second after the ask showed as `pending`, `kill -9`. The relay was back in the same second (10 asks and 8 sessions loaded in 9 ms). The app retried by itself with the same key and showed one answer, B, at 6.1 s of its 10 s: 4.0 s of model, 2.1 s for the killed attempt and the retry. Stored: one ask under the id the first attempt had been given, `answered`, one `llm_calls` row, one question, one photo, nothing left `pending`. The retried ask waited for one database read, 7.9 ms: the user row, because a relay that has just started has an empty cache until the next `/v1/warm`. The Python relay picked that question up on its next pass, 24 s later, and embedded it once it had downloaded its embedding model again (the local cache was gone). |

| Target | Result with the final code, fake model, ms | Met |
|---|---|---|
| R1, 30 phones, uploads on | nine runs: p50 2.2–3.2 (median 2.5), p95 4.3–15.3 (median 8.6, six of nine under 10), p99 5.2–18.4 (median 10.4) | p50 and p95 at the median of the runs: yes. p95 in every run: no, three of nine were above 10. p99 goal: no, by 0.4 ms at the median. |
| R2, one cold ask | 0.6 / 0.8 / 3.6 | yes |
| R3, one model call per key | 1,000 taps each sent again mid-ask: 1,000 model calls, no key with two, no disagreement on `ask_id` | yes |
| R5 | the contract suite on both relays; iOS 10 passed with no Swift file edited | yes |
| R6 | the same suite through the Rust relay as a proxy | yes |
| R8 | one `llm_calls` row for every attempt, also for refusals, errors and the hard cap; no content in either relay's log | yes |

Against Phase 3 (2.3 / 7.9 / 10.5) the difference is inside the spread between runs: the Claude
client and the proxy cost the ask path nothing that can be measured.

**A measurement that was thrown away.** The first attempt at step 4 took 17 minutes instead of
one and showed a p95 of 65 ms. Nothing had failed. `pmset -g log` showed that the Mac had gone
to sleep for 934 seconds in the middle of the first run and woke in the second the asks resumed.
The numbers above were taken with the Mac held awake, and `caffeinate -is` is now part of the
command.

**Still not verified.**

| What | Why it matters |
|---|---|
| A real model. No client has ever called one: Python, Rust or Swift. | The Rust client has only met a stand-in that replays what the API documents. The first real ask can still be refused for a reason no test here can see. |
| A physical iPhone or iPad | Camera, Wi-Fi and speech have only run in the Simulator. |
| A hosted relay, or a database that is not behind Docker Desktop on this Mac | The single-writer design is for one relay. Candidate A of call 2 was never measured. |
| HTTP/2 to the provider, and the TLS handshakes of a first burst | Both need the real API to be measured. |

---

## 6. Every promise in the form, and where the recording shows it

| Named in the form | Shown in |
|---|---|
| Load generator in Rust, raw sockets, 30 at once | 1.1, 1.4 |
| A stored metric from request in to model call | 1.2 |
| Four candidates timed: Python as it is, upload moved, hand-written handler, Rust | 1.4–1.7, 2.9 |
| Ask path ported to Rust: token check, multipart, joins, deadlines, event stream, storage | 2.2–2.7 |
| One black-box contract suite green on both relays | 2.1, 2.8 |
| The database round trip measured alone, hot and cold | 3.1 |
| Three placements of the check timed | 3.2 |
| The upload's effect on other requests | 1.5, 3.3 |
| Single-writer lock, keys loaded at startup, check from memory | 3.4, 3.5 |
| `kill -9` mid-ask, retry after the answer, second relay refused | 3.6 |
| Cargo run and test configurations, pytest runner, terminal, PostgreSQL console | 0.4, 1.1, 2.8, 3.1 |
| Photo upload signed by hand, no AWS SDK | 2.6 |
| The hand-written Python handler and the losing placements deleted | 1.6, 3.7 |
| Docs updated, with the Rust relay's status | 3.9 |

---

## 7. Risks on camera

| Risk | What to do |
|---|---|
| The tail moves by several ms between identical runs | 3 runs, compare medians, say "no difference" inside the spread. R1 is hard at p95 and a goal at p99 for that reason. |
| The load generator shapes the result | It did once (§1). Step 1.4 doubles its threads; the numbers must not move. |
| Candidate A cannot be installed in time | Say so, decide call 2 between D and F |
| Two implementations drift apart | The contract suite runs against both in every phase from 2 on |
| Phase 4's Claude client cannot be exercised for free | Request-shape and stream tests pin it. State plainly that it has never met the real API. |
| A paid tier is needed for the IDE's Database tool | `psql` in the built-in terminal: same queries, still inside the main app |
| You want Phases 4 and 5 on camera as well | About 2 h 20 min more. Add to the form: the Claude client and its tests, the reverse proxy and the switch back to Python, the Simulator check, and "Xcode (iOS Simulator)" as a supporting app. |

---

## 8. Not in this plan

| Skipped | Add it when |
|---|---|
| OpenAI-compatible providers in Rust | one of them needs the budget. Until then their asks go through Python. |
| A relay on several instances | it is hosted. One writer no longer holds: the claim row of the superseded plan is the way back. |
| A real model run | a key and a deliberate, billed run (BUILD_PLAN §6.4) |
| A free-threaded Python build | someone wants to retest call 1 without a rewrite |
| Practice, search, embeddings in Rust | never, unless a measurement asks for it |
| The deadline clock (the relay starts it after the upload, the phone at the tap) | it changes when `timeout` fires on every relay, so it is a contract change |

---

## Appendix A. Proposal form answers

Written in the first person, in plain professional language, for a reader who is not an engineer.
They describe the recording, Phases 1 to 3, and name only what it shows (§6). The same text, with
the charts and the step list, is in [PROPOSAL_REPORT.html](PROPOSAL_REPORT.html). The technical wording of
every commitment is in §3 to §5 of this plan. The report also carries the results of 2026-12-07 from
§5, in its own section and tables, next to the probe results of §1: the form answers still quote §1.

The sentences about experience come from the first draft of the form (five years across big data
engineering, machine learning and software engineering): change them to what is true. The numbers
are probe results from §1: run them again before citing them.

### Describe Apps

**Main app:** JetBrains Suite (IntelliJ, PyCharm, GoLand, CLion, WebStorm, Rider). Use CLion with
the Rust plugin, or IntelliJ IDEA Ultimate with the Rust and Python plugins. RustRover is not
named in the form's list.

**Supporting apps:**

```text
Docker Desktop
```

**Suggest an app / Why is this app relevant:** leave both empty.

### Expertise 1 of 3: What

```text
I build and run backend services, and the work I would show is on one of my own: AskRelay. It sits between an iPhone and an AI model. You photograph a quiz question, and the answer has to come back within a deadline of 5 to 60 seconds.

The service has one rule written into its design: its own share of the wait must stay under 10 milliseconds, a hundredth of a second. Everything else should be the AI thinking. Today that rule holds for one user and breaks when a class of 30 taps at the same moment.

On camera I do four things that, in my experience, take years to learn to do well.

1. I measure before I change anything. I write a small test program that plays 30 phones sending a photo at exactly the same instant, and I add a stopwatch that covers the whole wait, not only the convenient part. Then I time four versions side by side: today's Python code, two improved Python versions, and a version written in Rust, a language built for speed.

2. I rebuild the critical part in Rust without breaking anything. I move only the one path that is too slow, and I write one set of automated checks, from the phone's point of view, that the old and the new version must both pass.

3. I find out why the faster language alone is not enough. I measure the database on its own and show that it answers in under half a millisecond when it is busy, and more than ten times slower after a pause, which is the normal situation between two quiz questions. I also show that saving the photo at the wrong moment slows down everyone else.

4. I remove those delays without giving up safety. A retry must never be answered twice, because every answer is paid for. I redesign the service so that it checks its own memory instead of asking the database, and I prove this is safe by crashing it on purpose in the middle of an answer, by retrying after the answer has arrived, and by trying to start a second copy.

Tools on screen: a JetBrains development environment to run and test the Rust and Python code, its built-in terminal, and its database console.
```

### Expertise 2 of 3: Why

```text
Because the obvious answer is wrong here, and it takes experience to check instead of assume.

The obvious answer to "the service is too slow" is "rewrite it in a faster language". I tested exactly that before proposing anything. The same design rewritten in Rust was no faster where it mattered. The real cause was a step nobody suspects: one exchange with the database, which takes under half a millisecond in a speed test and 4 to 22 milliseconds in real life. Speed tests fire requests one after another. Real users pause between questions, and the first request after a pause is slow. You learn to test "after a pause" by having once trusted a test that did not.

The same is true of the measuring tool itself. My first test program made the problem look half as bad as it is, because it sent the 30 requests one after another instead of truly together. Knowing that your instrument can mislead you, and checking it, is a habit that takes years to form.

Finally, the fix is a real trade-off. Letting the service trust its own memory makes it fast. It is only safe if the service is guaranteed to be the only one in charge and remembers everything it handled before a crash. Accepting that trade-off, and then proving it holds by breaking the service on purpose, is a matter of judgment more than technique. So is the decision to rebuild only the slow part and keep the proven version in service until the new one has passed the same checks.
```

### Expertise 3 of 3: Novice

```text
A less experienced engineer would most likely fail in one of three ways.

They would rewrite everything in the faster language, test it with requests fired one after another, see an excellent number, and ship it. In real use the first question after a pause would be as slow as before, a full classroom would still miss the target, and there would be no easy way back.

Or they would make the number look good by dropping the safety check. The first time the service restarted, some users would be answered twice, and the owner billed twice.

Or they would keep saving the photo at the same moment as asking the AI, as today's code does. In my tests that one choice made the new, faster version about five times slower for a full classroom.

I avoid these because I measure first and decide second. Before writing this plan I timed the service with 30 simultaneous requests, against a target of 10 milliseconds:

- Today's version: 20 to 26 milliseconds in a typical case, up to 100 in the worst cases.
- The best Python version I could build: 7 to 8 typically, 13 to 16 in the worst cases. Still over.
- The same design rewritten in Rust: 8 to 12 typically, 24 to 35 in the worst cases. No better.
- Rust with the two real causes removed: 2 to 3 typically, and 5 to 8 for 19 requests out of 20.

Five years across data engineering, machine learning and backend work taught me that order: write down the target, build the measuring tool, try the cheap fixes honestly, and only then pay for the expensive one.
```

### Anticipated judgment calls

```text
I expect five decisions. For each one I write the rule down before I measure, so the numbers decide and not my preference.

1. Do we need a new language at all?

What I decide: whether to keep improving the existing Python code or to rebuild the critical path in Rust.

What I weigh: a rebuild is the most expensive option and adds a second technology to maintain, so the existing code gets its best chance first. I build and time four versions with the same test: today's code, a version that saves the photo later, a version stripped to the minimum, and Rust.

My rule: if any Python version keeps 19 requests out of 20 under 10 milliseconds with 30 users at once, we stay with Python. A difference smaller than the variation between two identical test runs does not count.

Why it takes experience: it is tempting to assume "Python is slow" and jump to the rewrite. Experience says to build the alternatives and let them compete.

2. Where should the safety check live? (Depends on decision 1: it only arises once the Rust version exists.)

What I decide: before asking the AI, the service checks that this question has not been answered already. Today it asks the database. That is simple and safe, and it is also the slowest step.

Options: keep asking the database as today; keep asking it, but run the database in a faster setup; or let the service check its own memory.

What I weigh: the first two keep the service simple, and any copy of it could do the job. The third is much faster, but it makes one service the single keeper of that knowledge.

My rule: the faster database setup wins only if it brings 19 requests out of 20 under 5 milliseconds, half the budget, because a database hosted elsewhere will always be slower than a local one. Otherwise the service checks its own memory.

Why it takes experience: you have to recognise a delay that only appears after a pause, which a standard speed test never shows.

3. How do we stay safe once the check is in memory? (Depends on decision 2.)

What I decide: how to guarantee that no question is ever answered twice, even after a crash.

Options: a lock that guarantees a single service is in charge, plus reloading the list of handled questions at startup; a reservation written to the database before each answer, which is safe but brings a delay back; or a change to the phone app, which is safe but alters the agreement between app and service.

How I decide: by breaking it on purpose. I crash the service in the middle of an answer and retry, I retry after the answer has arrived, and I try to start a second copy.

Why it takes experience: the risk sits in what survives a crash, and ordinary tests never go there.

4. When should the photo be saved? (Depends on the measurements of phases 1 and 3.)

Options: at the same moment as asking the AI, which is today's rule, or just after the answer has been sent.

How I decide: by its measured effect on the other 29 users in the class.

5. How much do we rebuild? (Depends on decision 1.)

What I weigh: rebuilding everything leaves one technology to maintain, but spends weeks on parts that are already fast enough. Rebuilding only the slow path means two technologies must behave identically, which I control with one shared set of checks.

My choice, if the numbers confirm it: only the path that answers questions moves. The practice page, the search and the rest stay as they are, and the current version stays in service until the new one is complete. That last step comes after this recording.
```

### Workflow 1 of 4: Phases

```text
The work has three phases, and each one hands something to the next.

Phase 1. Measure, and give the current code a fair chance. I build the test program that simulates a classroom, add an honest stopwatch to the service, record where we stand today, and try two cheaper improvements in Python. Result: a table that says whether a rebuild is needed, and the test tools that every later phase reuses.

Phase 2. Rebuild the critical path in Rust, with the same design. I first write the shared checks and confirm that the current version passes them. Then I build the Rust version until it passes the same checks. Measured with the tools from phase 1, it shows that a faster language alone is not enough. That finding is the question phase 3 answers.

Phase 3. Remove what still stands in the way. With the Rust version from phase 2 and the tools from phase 1, I measure the database on its own, compare three places for the safety check, and compare two moments for saving the photo. I then build the chosen design, delete the alternatives, crash the service on purpose to prove it is safe, and check the result against the targets I wrote down before phase 1.
```

### Workflow 2 of 4: Rising complexity

```text
Each phase adds a difficulty the previous one did not have.

Phase 1 is observation: one program, one kind of load, nothing at risk.

Phase 2 adds a second version of the same service in another language. From then on every behaviour has to hold twice, and one set of checks has to prove it.

Phase 3 changes the design itself. Speed now depends on the service remembering things, so correctness depends on what happens when it starts, when it crashes and when a second copy appears. It has to hold with 30 users at once and when I pull the plug in the middle of an answer.
```

### Workflow 3 of 4: Constraints and decisions

```text
All of these were written down in the project before this work began.

Speed. The service's own delay must stay under 10 milliseconds, inside user deadlines of 5 to 60 seconds. This drives the three main decisions: the language, where the safety check lives, and when the photo is saved.

Cost. Every answer from the AI model is paid for, so answering the same question twice is a billing defect and not only a bug. Cost also shapes how I test: every measurement uses a stand-in for the AI, so the whole recording costs nothing.

Safety rules. A retry never produces a second answer. Only the data that is needed is stored. Photos, questions, answers and access keys are never written to logs. Access is refused whenever anything is in doubt.

Compatibility. The iPhone app, and a second version of the service that runs on an iPad, follow the same agreement. The new version has to follow it to the letter, so the app is not touched. One shared set of checks enforces this.

Simplicity. No new outside component when one already in the project does the job.

Reliability. The service runs on a single Mac and must recover by itself after a crash or after the computer sleeps, with nobody stepping in. This decides how it starts, and why it stops instead of guessing when something looks wrong.
```

### Workflow 4 of 4: Changes to your files

```text
I start from the project as it is today: a working Python service of about 1,500 lines with 19 automated tests, an iPhone app, and no Rust code.

At the end of the recording:

- A new Rust service exists next to the Python one, with its own tests. It handles the path that answers questions, passes the same checks as the Python version, and meets the speed target in tests. It is not yet switched on for real users.
- A test program that simulates a classroom is part of the project, so the speed target can be checked again at any time.
- The Python service is improved: it measures the whole wait, and it saves the photo after the answer instead of during it.
- The database gains one new measurement, added through a versioned change.
- One shared set of checks covers both versions.
- The documentation is updated with the measured results, the new rules, and a plain statement of what is verified and what is not yet.
- The iPhone app is not touched.

The trial versions that exist only to compare options are deleted before the end.
```
