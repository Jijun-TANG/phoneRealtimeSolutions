# AskRelay: Build Plan, process safety

> **Superseded on 2026-12-06 by [BUILD_PLAN_RUST.md](BUILD_PLAN_RUST.md).** A cleaner load
> generator showed the burst is worse than §1 says (20–26 ms median, not 12–14), and that Python
> cannot hold 10 ms at 30 phones. The form answers in Appendix A describe this old task. The
> claim, lease and fencing design below stays valid for a relay hosted on several instances.

One model call per tap when the relay runs as more than one process, without leaving the
latency budget. This file is the script for the recorded task and the engineering plan behind it.

| | |
|---|---|
| Files | Since 2026-12-13 `relay/` is `relay-py/`; `main.py` is split into `main.py`, `routes/` and `asks/`, `store.py` into `store/`, `photos.py` and `embeddings.py`, `llm.py` into `llm/`. The file names and line numbers below are older. |
| Status | Plan, not started. Written 2026-12-06 from a probe of the current code (§1). |
| Parent | [BUILD_PLAN.md](BUILD_PLAN.md): row 7 of §11, and the blocker behind "Cloud hosting of the relay" in §0. |
| Recorded in | PyCharm (main app). Docker Desktop runs Postgres and the S3 store. Xcode's iOS Simulator for the last check. |
| Cost | $0. Every run uses `LLM_PROVIDER=fake`. All measurements use database `askrelay_test` and bucket `askrelay-test`. Only the last Simulator check (5.5) runs on the normal `.env`, still with the fake model. |
| Time | About 4 h 45 min of work in five phases (§5). |
| Form answers | Appendix A, ready to paste. §6 maps every promise in them to the step that shows it. |

---

## 0. The problem

The relay keeps asks in flight in a Python dict: `INFLIGHT` at
[`INFLIGHT`](../relay-py/app/asks/flights.py). So the rule "a retry joins the running ask or replays the
stored one, never a second model call" holds inside one process only. The code says so in a
`ponytail:` note, and CLAUDE.md makes "one uvicorn worker" an invariant. (Since 2026-12-13 an ask that *failed* is run
again by the next request with its key, on purpose: BUILD_PLAN §4.3. The problem below is unchanged.)

That invariant gets broken without anyone deciding to break it:

* **A restart during an ask.** The Mac sleeps, the relay crashes, or a new version is started.
  The phone retries with the same key 400 ms later ([RelayClient.swift](../ios/AskRelay/Core/Network/RelayClient.swift)).
* **Any hosted runtime.** A deploy keeps the old and the new instance alive at the same time,
  even with "one instance" configured.
* **`uvicorn --workers 2`**, which looks like a free speed-up.

When it breaks, nothing fails loudly. Every response is HTTP 200 with a complete
`accepted → answer → review → done` stream. The model is called and billed twice, and the phone
is left holding ids that no longer exist (§1).

A second question sits behind the first: **is a second process worth having at all?** The
answer is a number, not an opinion, so this plan measures it before building anything.

---

## 1. What a probe found on 2026-12-06

Setup: this Mac (Apple M3, 8 cores), Postgres 17.12 + pgvector 0.8.7 in Docker Desktop, uvicorn
with its default loop, fake model answering in 60 ms, one 300 KB photo per ask, loopback network.
The repository was not modified: the relay was wrapped from outside.

**These numbers are why the plan looks the way it does. They are not the result.** Phases 1 and 2
measure all of it again on camera with the real harness.

| Setup | Measured | Result |
|---|---|---|
| 1 process, 1 phone at a time | `overhead_ms` p50 / p95 / p99 | 3 / 6 / 7 ms. Inside the 10 ms budget. |
| 1 process, 10 phones at once | same | 9 / 23 / 28 ms |
| 1 process, 30 phones at once (7 runs) | same | p50 12–14, p95 20–40, p99 21–54 ms. **Over budget.** |
| same | time before the handler reaches its DB call, which `overhead_ms` does not include | p50 12–15 ms, p99 17–22 ms |
| same | time outside the model, as the client saw it | p99 63–88 ms. Inside the 200 ms goal. |
| `uvicorn --workers 4`, 30 phones (3 runs) | share of asks taken by the busiest worker | 62–69 % |
| same | `overhead_ms` p99 | 57–78 ms. **Worse than one process.** |
| 4 processes on 4 ports, evenly loaded (3 runs) | `overhead_ms` p50 / p99 | 7–9 ms / 13–38 ms. The median improves, the tails overlap. |
| 2 processes, the retry reaches the other one while the first ask runs (20 taps) | model calls stored | **40 for 20 taps.** Every response 200, every stream `answered`, 0 errors logged. |
| same | ids | the two streams report different `ask_id`s. 20 of 40 are not in the database. 20 question ids given to a phone no longer exist. |
| `uvicorn --workers 2`, same test | taps with two model calls | 3 of 20. Intermittent, so easy to miss. |
| 1 process, a `pending` row as a kill leaves it (inserted by hand), then the retry | `ask_id` | the retry is told an id that is not stored. A later replay returns a different one. |
| Postgres, one connection, 400 statements each | read-only select · synced one-row insert · same insert with `synchronous_commit = off` in a pipelined transaction | p50 0.2 · 0.3 · 0.8 ms. p99 0.9 · 1.6 · 1.5 ms. |
| 2 connections, same key, READ COMMITTED | `ON CONFLICT DO NOTHING` plus a select, in one statement | the loser gets neither a claim nor the existing row |
| `ALTER TABLE asks ADD COLUMN` × 4, all nullable | duration, rewrite | 12 ms, no table rewrite |
| an idle transaction, then `ALTER TABLE` with no `lock_timeout` | a plain `SELECT` issued afterwards | blocked until the idle transaction ended |
| pool opened in advance (`min_size = max_size = 10`) | `overhead_ms` p99 at 30 phones | first run 21 vs 54 ms. Repeated: 36–39 vs 30–31 ms. **No effect. Not in the plan.** |

Three things follow:

1. The duplicate is real, silent and cheap to reproduce. It is the main defect.
2. More processes are not a speed-up by themselves. `--workers` spreads load badly on macOS, and
   even a perfect spread only moves the median by about 5 ms against deadlines of 5 s and more.
   So the guard is justified by correctness (restarts, deploys, hosting), not by speed.
3. One run proves nothing here. The pool "fix" looked like a 2.5× win and was noise.

---

## 2. Fixed constraints

All of these were written in the repository before this plan.

| Constraint | Source | What it rules out |
|---|---|---|
| Relay time before the model call under 10 ms. Everything except the model under 200 ms. Deadlines of 5, 10, 30, 60 s. | BUILD_PLAN §4.6 | a second DB round trip, any wait that grows with model time |
| Exactly one local DB round trip before the model call | CLAUDE.md invariants | "check, then insert" as two statements |
| A retry never causes a second model call | CLAUDE.md, BUILD_PLAN D3 | any design with a race window |
| One wire contract for the Python relay, the Swift relay and the app | BUILD_PLAN §6 | new events, new fields, new status codes |
| Applied migrations are never edited | CLAUDE.md | changing `001_init.sql` |
| Only required data is stored | BUILD_PLAN §5.1 | keeping event copies after an ask ends |
| Every model attempt writes an `llm_calls` row | CLAUDE.md | dropping the row of an attempt that lost its lease |
| 10 pooled connections per process, `max_connections` 100, `statement_timeout` 5 s | [store/db.py](../relay-py/app/store/db.py), Postgres defaults | one connection or one lock held per ask in flight |
| A model call costs money (about $0.03–0.11 per ask on the 10–60 s tiers) | BUILD_PLAN §4.5 | measuring with a real model |
| No new dependency when an installed package does the job | CLAUDE.md conventions | a load-testing tool, an async S3 client, a queue |

---

## 3. Targets, written before measuring

| # | Target | Measured by |
|---|---|---|
| T1 | One model call per `Idempotency-Key` across processes: 0 keys with two `llm_calls` rows in 1,000 retried taps over 4 processes. A takeover after a real crash, or after a pause longer than the lease, is the only second attempt allowed. | `bench retry` + SQL |
| T2 | Exactly one DB round trip between handler entry and the model call (user cache warm) | new test in `test_api.py` |
| T3 | One phone: `overhead_ms` p99 ≤ 10 ms with the guard on. The probe baseline is 7 ms, so the guard may add about 2 ms. | `bench burst --phones 1` |
| T4 | 30 phones at once, one process: `overhead_ms` p50 and p95 no worse than the Phase 1 baseline beyond the run-to-run spread. Time outside the model, as the phone sees it, p99 ≤ 200 ms. | `bench burst --phones 30`, 3 runs |
| T5 | A retry served by another process gets the answer within 150 ms (p95) of the owner sending it | `bench retry`, both streams on one clock |
| T6 | Owner killed mid-ask: the retry is answered under the same `ask_id` within lease + model time + 0.5 s. Owner paused for less than the lease: no takeover. Paused for longer: takeover, and the old owner's late write is refused. | `test_processes.py` (`kill -9`, `SIGSTOP`/`SIGCONT`) |
| T7 | Migration applied under load: 0 failed asks, no ask delayed by more than 50 ms, and the DDL gives up after a 2 s `lock_timeout` instead of queueing | `bench steady` + `pg_locks` |
| T8 | The wire contract did not move: no Swift file edited, `ios/AskRelayTests` 10 passed, relay tests 19 + new all passed | `xcodebuild test`, `pytest` |

**What counts as a difference.** 600 asks per run, 3 runs per configuration, compare the median of
each percentile. A gap smaller than the spread between runs is written down as "no difference".

---

## 4. The main call: three guards, one rule

All three must turn the Phase 2 tests green. They are built behind one switch, `ASK_GUARD`, that
exists only during Phase 3 and is deleted in Phase 4.

| | A. Claim row | B. Lock held for the ask | C. Route by key |
|---|---|---|---|
| How | The one pre-model statement inserts the `asks` row. The process whose row went in owns the ask. | `pg_try_advisory_lock(hashtextextended(key::text, 0))` in the same round trip as today's read, on a connection kept until the ask ends. This is the family the code comment points to (`SELECT … FOR UPDATE`). | No code. N single-worker processes, requests hashed on `Idempotency-Key`. The bench does the hashing itself, which is the best case of a proxy. |
| Cost on the critical path | one committed write (a WAL flush) | none at low load | none |
| Expected weak point | the flush, and the race if written as insert-then-select | one of 10 pooled connections pinned per ask for up to 90 s; session state does not survive a transaction pooler | an owner that dies, or a change in the number of processes, moves keys to a process that knows nothing |
| Other processes get the result by | polling the row | polling the row | not applicable |

**Rule, fixed in advance:**

1. Any duplicate in the retry storm disqualifies.
2. A pre-model wait that grows with model time disqualifies. Test with the fake model at 2 s and 30 phones.
3. The guard must hold when the owning process is killed and when the number of processes changes.
4. Among what is left: lowest `overhead_ms` p99 at one phone, which must meet T3. On a tie, the least code.

Expected outcome, to be confirmed or overturned on camera: A. If B or C wins, Phase 4 shrinks to
that candidate's own hardening, and the lease work below applies to A only.

**The claim statement.** Verified against the real schema in the probe for eleven cases: fresh
claim, live owner, dead owner, fenced write, finished ask, another user's key, unknown session,
ended session, replay after the session ended, a `pending` row from before the migration, and
the two-connection race.

```sql
with s as (
  select id, subject, ended_at from sessions where id = %(session)s and user_id = %(user)s
), c as (
  insert into asks (id, session_id, client_id, deadline_s, note, client_prep_ms, recv_ms, model, owner, lease_until)
  select %(ask)s, s.id, %(key)s, %(deadline)s, %(note)s, %(prep)s, %(recv)s, %(model)s, %(owner)s,
         now() + make_interval(secs => %(lease)s)
  from s where s.ended_at is null
  on conflict (client_id) do update set
    owner       = case when asks.status = 'pending' and asks.session_id = excluded.session_id
                            and coalesce(asks.lease_until, '-infinity') < now()
                       then excluded.owner else asks.owner end,
    lease_until = case when asks.status = 'pending' and asks.session_id = excluded.session_id
                            and coalesce(asks.lease_until, '-infinity') < now()
                       then excluded.lease_until else asks.lease_until end
  returning id, status, owner, session_id
), e as (  -- a finished ask is replayed even after its session ended
  select a.id, a.status, a.owner, a.session_id from asks a where a.client_id = %(key)s
)
select (select row_to_json(s) from s) as session,
       (select row_to_json(c) from c) as claim,
       (select row_to_json(e) from e) as existing;
```

`DO UPDATE` rather than `DO NOTHING` is the point: it waits for a concurrent insert of the same
key and then returns the committed row, so the loser of a race always learns who owns the ask.
Phase 3 runs before migration 003, so it uses the same statement without `owner` and
`lease_until`: the conflict clause is `do update set client_id = excluded.client_id`, and
ownership is "the returned id is the one I proposed". Phase 4 adds the two columns.

```mermaid
flowchart TD
  R[POST asks, key K] --> M{K in this process's INFLIGHT?}
  M -- yes --> J[join the flight: every event live]
  M -- no --> C[claim: one statement, one round trip]
  C --> D{what came back}
  D -- "status is not pending" --> P[replay from storage]
  D -- "owner is me" --> O[own it: call the model, heartbeat, fenced writes]
  D -- "owner is someone else" --> F[follow: poll the row every 100 ms]
  F -- "answer_event appears" --> A[send answer]
  F -- "status changes" --> P
  F -- "lease ran out" --> C
```

---

## 5. Phases

Each phase ends with all tests green and one commit, so PyCharm's diff shows what it changed.

### Phase 0. Preflight (10 min)

1. PyCharm: open the repository root, interpreter `relay-py/.venv`, mark `relay-py` as a sources root.
2. `git init` and a first commit. Nothing is pushed.
3. Docker Desktop running, then `docker compose up -d`.
4. Run the relay tests in PyCharm's test runner: **19 passed**.
5. PostgreSQL console on `askrelay_test` (the Database tool window, or
   `docker compose exec db psql -U askrelay askrelay_test` in the built-in terminal).

### Phase 1. Instrument and baseline (45 min)

Goal: numbers that can be trusted, and a guard on the invariant before touching the hot path.

| Step | File | What |
|---|---|---|
| 1.1 | `relay-py/app/config.py`, `llm.py`, `.env.example` | `FAKE_TTFA_S` and `FAKE_REVIEW_S` read from the environment, so the bench can make the fake model as slow as a real one. `llm.FAKE_TTFA_S` stays a module attribute: the existing tests patch it. |
| 1.2 | `relay-py/migrations/002_recv_ms.sql`, `main.py`, `store.py` | A pure ASGI middleware stamps the moment the headers arrive. `recv_ms` = arrival → handler entry (upload, multipart parsing, auth). Today's clock starts at [main.py:349](../relay-py/app/asks/run.py), after all of that. `overhead_ms` keeps its meaning, so stored history stays comparable. Not on the wire. |
| 1.3 | `relay-py/tests/test_api.py` | Count pool checkouts between handler entry and the first call to `llm.stream_answer`: assert 1. Note the cold case in the plan: a process that has not seen the user for 30 s does 2. |
| 1.4 | `relay-py/bench/burst.py` (new, about 150 lines, `httpx` + `psycopg`, both installed) | Sets the test environment itself (as `tests/test_api.py` does) and starts the relay processes, so nothing it does can reach the dev database. Modes: `burst` (N phones at the same instant), `retry` (same key again while the first ask runs, sent to another process), `steady` (background load), `migrate` (run the migration runner on the test database). `--procs N` gives one process per port, `--workers N` one shared socket. Reads `recv_ms`, `overhead_ms`, `ttfa_ms` and `llm_calls` counts from Postgres. Prints p50 / p95 / p99 per run and each process's share of the asks. |
| 1.5 | terminal | Baseline on one process at 1, 10 and 30 phones, 3 runs each. Double the generator's own process count once: the numbers must not move, otherwise the generator is the bottleneck. |

```bash
uv run python -m bench.burst burst --procs 1 --phones 30 --runs 3
```

Done when: the baseline table is filled, `recv_ms` is stored, the round-trip test is green.
Produces for later phases: the harness, the baseline, and the size of the part `overhead_ms` cannot see.

### Phase 2. A second process: what it buys and what it breaks (35 min)

Uses the harness and the baseline from Phase 1.

| Step | Command or file | Expected from the probe |
|---|---|---|
| 2.1 | `bench burst --workers 4 --phones 30` (one shared socket) | one worker takes 60–70 %, p99 worse than one process |
| 2.2 | `bench burst --procs 4 --phones 30` (one process per port, even spread) | median down from 12–14 to 7–9 ms, tails overlap |
| 2.3 | `bench retry --procs 2 --taps 200 --model-s 1.0` | two model calls per tap, every response 200 |
| 2.4 | PostgreSQL console | the evidence: `llm_calls` per key, `ask_id`s that are not stored, question ids that no longer exist |
| 2.5 | two processes, fake model at 2 s: `kill -9` the one that owns an ask, send the retry to the other | the `ask_id` changes ([store.py:164](../relay-py/app/store/asks.py): the upsert keeps the old row id, the stream reports a new one) |
| 2.6 | `relay-py/tests/test_processes.py` (new) | two real relay processes on two ports: a retry on the other process must share one `llm_calls` row and one `ask_id`; a `pending` row left by a kill must keep its id. **Red.** |

```sql
select a.client_id, count(c.id) as model_calls
from asks a join llm_calls c on c.ask_id = a.id
group by 1 having count(c.id) > 1;
```

Done when: the two tests fail for the reason above, and the table says what a second process is worth.
Produces: the red tests every candidate must pass, and the input to judgment call 5 (Appendix A).

### Phase 3. Three guards, built and timed (75 min)

Uses the red tests from Phase 2 and the harness and baseline from Phase 1.

1. `ASK_GUARD=memory|claim|lock`, read once in `main.py`. Spike code, deleted in Phase 4.
2. Build A (the statement of §4 without leases) and a minimal follower: poll `status` every 100 ms, then replay.
3. Build B: lock in the read-only round trip, connection kept with `pool.getconn()` until the ask ends.
4. C needs no code: `bench … --procs 4 --route key`.
5. Time each: `burst` at 1 and 30 phones on 1 and 4 processes; `retry` with 200 taps; B again with
   `--model-s 2.0` at 30 phones; peak connections from `pg_stat_activity`; kill the owner once per candidate.
6. For A only: the cost of the commit. `synchronous_commit` on, against off in a pipelined transaction
   (`conn.pipeline()` + `SET LOCAL`, still one round trip), single and under the burst.
7. `EXPLAIN (ANALYZE, BUFFERS)` on the claim: two index lookups, one arbiter index, no sequential scan.
8. Fill the decision table and apply the rule of §4.

| Candidate | duplicates / 200 | `overhead_ms` p99, 1 phone | p50 / p95, 30 phones | peak connections | owner killed |
|---|---|---|---|---|---|
| memory, 1 process (baseline) | | | | | |
| A. claim row | | | | | |
| B. held lock | | | | | |
| C. route by key | | | | | |

Done when: the table is filled from three runs each and one candidate is chosen out loud, with the rule.

### Phase 4. Build the winner out (90 min)

Assumes A. Uses the Phase 3 statement, the Phase 1 burst (for the lease), and the relay still running the old in-memory guard (for the live migration).

| Step | File | What |
|---|---|---|
| 4.1 | `store.py` | The migration runner takes `pg_advisory_xact_lock` and re-checks inside it, so two processes starting together do not both apply a file. Commit. |
| 4.2 | `relay-py/migrations/003_claims.sql`, terminal, PostgreSQL console | **Apply it live.** Order matters: start `bench steady` first, so the relay serving traffic was started before the file existed. Then save the file (`owner uuid`, `lease_until timestamptz`, `answer_event jsonb`: all nullable, so metadata only; first line `set local lock_timeout = '2s'`) and run `bench migrate` beside the load. Watch `pg_locks`, the bench's per-second maximum and its failure count (T7). Then show the hazard in a transaction that is rolled back: one idle transaction on `asks` plus an `ALTER` without `lock_timeout` stalls the bench; with it, the `ALTER` gives up after 2 s and the bench does not notice. |
| 4.3 | `store.py` | `claim()` replaces `precheck()`. `insert_ask()` becomes a fenced update of `images` and `overhead_ms`. `finish_ask()` writes `where client_id = … and owner = …`; when that matches no row, it writes only the `llm_calls` row. `answer_event` is set to NULL at the end. |
| 4.4 | `main.py` | `create_ask` branches on the claim: replay, own, or follow. `INFLIGHT` stays as the same-process fast path and its `ponytail:` note is rewritten. |
| 4.5 | `main.py` | Owner: stores `answer_event` when the answer arrives (beside the stream), renews the lease every third of it, logs how late each renewal ran. Follower: `accepted` at once, `answer` when `answer_event` appears, replay when the status changes, claim again when the lease has run out. |
| 4.6 | terminal | **Set the lease from data.** Run the 30-phone burst and read the worst renewal lateness. Lease = the larger of 1 s and 10 × that lateness. Check the other side: lease + model time must leave the 5 s tier a chance. |
| 4.7 | `main.py`, `llm.py` | Per-process state. Each process keeps its own provider connection warm on a timer, because a phone's `POST /v1/warm` reaches one process only. Its effect needs a real key and is **not measured here**. The embedder also loads once per process: a `ponytail:` note, not a fix. |
| 4.8 | `relay-py/tests/test_processes.py` | Add: owner killed → taken over once under the same id; owner paused for less than the lease → no takeover; paused for longer → takeover and the old write refused, two `llm_calls` rows, one stored result. |
| 4.9 | `main.py` | Delete candidate B, the switch and the spike follower. |
| 4.10 | `docs/BUILD_PLAN.md`, `CLAUDE.md`, `.env.example` | BUILD_PLAN §1.3 (a new decision row), §4.1, §4.3, §5.2–5.3, §10, §12. In CLAUDE.md the "one uvicorn worker" invariant is replaced, and "nothing before the model call except one local DB round trip" now says that the round trip writes the claim. |

Done when: `pytest` is green including the Phase 2 tests, and `ASK_GUARD` appears nowhere.

### Phase 5. Prove it (30 min)

The same harness and tests, now as acceptance against §3.

1. `bench burst`: 1 and 30 phones, 1 and 4 processes, 3 runs → T3, T4.
2. `bench retry --procs 4 --taps 1000 --model-s 1.0` → T1, T5.
3. `pytest`: all green → T2, T6. Run the pause test once by hand in the terminal so the takeover is visible.
4. `xcodebuild test` from the built-in terminal: 10 passed, no Swift file in the diff → T8.
5. iOS Simulator: run the relay as in real use but with `--workers 4` and `FAKE_TTFA_S=4`, pair the
   unchanged app, tap Ask, then kill the workers (`pkill -9 -P <uvicorn pid>`). uvicorn restarts them,
   the app retries by itself and shows one answer. One `asks` row, one stored result.
6. Decide call 5: is more than one process recommended on the Mac? Write the measured gain and the answer into BUILD_PLAN §4.1.
7. Write the measured tables into BUILD_PLAN §4.6 and §11, with what is still not verified:
   no real model, no physical device, no hosted runtime, no real load balancer, Linux accept behaviour.

---

## 6. Every promise in the form, and where the recording shows it

| Named in the form | Shown in |
|---|---|
| Burst and retry harness, p50 / p95 / p99 over repeated runs | 1.4, 1.5 |
| `overhead_ms` starts its clock too late | 1.2, 1.5 |
| Two model calls for one key, proved from the database | 2.3, 2.4 |
| `--workers 4` spreads load unevenly and worsens the tail | 2.1 |
| Three designs built and timed against 10 ms | Phase 3 |
| Commit durability measured, on against off | 3.6 |
| Lease, heartbeat, fencing token; kill and pause of the owner | 4.5, 4.6, 4.8, 5.3 |
| `ALTER TABLE` with `lock_timeout`, runner under an advisory lock, applied under load | 4.1, 4.2 |
| pytest runner, several relay processes, PostgreSQL console (`EXPLAIN`, `pg_stat_activity`, `pg_locks`) | 0.4, Phase 3, 3.5, 3.7, 4.2 |
| Swift tests untouched, one ask from the iPhone app in the Simulator | 5.4, 5.5 |
| Losing candidates deleted | 4.9 |

---

## 7. Risks on camera

| Risk | What to do |
|---|---|
| The tail moves by 20 ms between identical runs | 3 runs, 600 asks, compare medians, say "no difference" when the gap is inside the spread |
| The load generator is the bottleneck | step 1.5: double its processes, numbers must not move |
| A candidate "wins" at one phone and loses at thirty | the rule of §4 is fixed before measuring; fill the whole table before choosing |
| Docker Desktop's disk is not a real disk, so the commit cost here is optimistic | say so: the conclusion on `synchronous_commit` holds for this machine, and the rule (measure, then decide) holds everywhere |
| PyCharm's Database tool needs a paid tier | use `psql` in the built-in terminal: same queries, still inside the main app |
| The Simulator step eats time | it is the last step. If it is cut, remove "Xcode (iOS Simulator)" from the form's supporting apps and the Simulator sentence from Workflow 1 (phase 5). Decide before submitting: the recording must show what the form names. |

---

## 8. Not in this plan

| Skipped | Add it when |
|---|---|
| The cloud deployment itself | this plan is done and neither the Mac nor the iPad can stay on. The guard is the blocker it removes. |
| A load balancer on the Mac | Phase 5 says several processes are worth it (the probe says the gain is about 5 ms at the median) |
| `LISTEN/NOTIFY` for followers | follower lag misses T5 with polling. It needs one dedicated session per process and fails silently when that session drops. |
| One embedding job loop for all processes | several processes are recommended and memory matters |
| The deadline clock (the relay starts it after the upload, the phone at the tap) | it changes when `timeout` fires on both relays, so it is a contract change with Swift work |
| A real model | a key and a deliberate, billed run (BUILD_PLAN §6.4) |

---

## Appendix A. Proposal form answers

Written in the first person for pasting. The sentences about experience come from the first
draft of the form (five years across big data engineering, machine learning and software
engineering): change them to what is true.

### Describe Apps

**Main app:** JetBrains Suite (IntelliJ, PyCharm, GoLand, CLion, WebStorm, Rider). The IDE used is PyCharm.

**Supporting apps:**

```text
Docker Desktop, Xcode (iOS Simulator)
```

GCP Console, Supabase, Jupyter Notebook, GitHub Actions and Excalidraw are removed: this plan does
not open them, and the form asks not to list apps that are not used.

**Suggest an app / Why is this app relevant:** leave both empty.

### Expertise 1 of 3: What

```text
All of the work is on AskRelay, my FastAPI + PostgreSQL relay: a phone sends a photo of a quiz question and must get the answer inside a 5 to 60 s deadline. The repository has a written budget of under 10 ms of relay time before the model call. In PyCharm I will show:

1. Tail-latency measurement. I write a load harness that makes 30 phones tap at the same instant, read p50/p95/p99 over repeated runs, and show that the stored metric overhead_ms starts its clock after the upload is parsed, so it misses part of the cost it is meant to guard.

2. Diagnosis of a failure that returns HTTP 200. With a second relay process, a retried ask calls the paid model twice and gives the phone ids that no longer exist. Nothing is logged, so I prove it from the database: two llm_calls rows for one Idempotency-Key.

3. Three cross-process idempotency designs in PostgreSQL, each built and timed against the 10 ms budget: a claim row written in the single pre-model round trip (INSERT ... ON CONFLICT DO UPDATE ... RETURNING), a session advisory lock held for the ask, and routing by key hash.

4. Crash safety for the chosen design: a lease with a heartbeat and a fencing token, tested by killing and by pausing the process that owns an ask.

5. A schema change on a table under load: expand-only ALTER TABLE with lock_timeout, a migration runner serialised by an advisory lock, applied while the previous code is serving traffic.

PyCharm features on camera: the pytest runner, run configurations for several relay processes, the built-in terminal, and the PostgreSQL console for EXPLAIN (ANALYZE, BUFFERS), pg_stat_activity and pg_locks.
```

### Expertise 2 of 3: Why

```text
None of these problems shows up in a test suite or at low load. All 19 tests pass and a single ask measures 3 ms, yet 30 simultaneous asks put the tail several times over budget, and a second process double-bills. Finding them takes a mental model that only comes from having been wrong before: a metric measures only what lies between its two timestamps; work that runs "beside" the model call for one request sits in front of the model call for the next request on the same event loop; more workers do not share load evenly, and they multiply every piece of per-process state (flight map, connection pool, auth cache, warm provider connection).

The candidate designs also fail in ways the documentation does not headline. Under READ COMMITTED, ON CONFLICT DO NOTHING followed by a read gives the loser of a race neither a claim nor the existing row, because its snapshot predates the winner's commit. A lock held during a 3 to 60 s model call pins one of ten pooled connections per ask and stops working behind a transaction pooler. A lease without a fencing token lets a paused process overwrite a newer result. An ALTER TABLE waiting behind one idle transaction blocks every later query on that table. Each of these is usually learned from one incident. Choosing between designs under a 10 ms budget means holding all of them at once, and knowing that a 20 ms gap between two benchmark runs can be noise.
```

### Expertise 3 of 3: Novice

```text
A novice would: (1) trust overhead_ms = 3 ms and never test a burst; (2) "scale" with uvicorn --workers 4, where on this Mac one worker takes over 60% of the asks, the p99 gets worse, and retries start calling the model twice while every response is 200 and every test passes; (3) repair that with the lock the code comment suggests (SELECT ... FOR UPDATE, or an advisory lock, held during the model call), which works for one user and stalls the eleventh simultaneous ask; (4) write the claim as insert-then-select and bring the duplicate back in the race; (5) add a timeout takeover with no fencing; (6) run the migration without lock_timeout; (7) report a single run's p99 as a finding.

I will not, because I measure before I design. A probe run on this repository before writing the plan (fake model, test database) gave, for one process and 30 phones at once, overhead_ms p50 12-14 ms and p99 21-54 ms against the 10 ms budget, plus about 14 ms before the handler that the metric never records. With two processes it gave 40 model calls for 20 taps and no error in any log. One fix I expected to help, opening the connection pool in advance, vanished when the runs were repeated, so it is not in the plan. That is the habit five years of data engineering, machine learning and backend work gave me: write the target down, build the instrument, reproduce the failure, time the candidates, and delete the ones that lose.
```

### Anticipated judgment calls

```text
1. The main call: how one Idempotency-Key gets exactly one model call across processes.
Options: (A) a claim row written in the one pre-model DB round trip; (B) a session lock held for the ask, which is the upgrade path the code comment names; (C) no database change, route requests by key hash.
Trade-offs: A puts a committed write on the critical path. B pins a pooled connection per ask for up to 90 s and depends on session state. C costs nothing but breaks when a process dies or the number of processes changes.
I build all three and time them with one harness (1 and 30 phones, 1 and 4 processes, 3 runs each): duplicates in a retry storm, overhead_ms p50/p95/p99, peak connections, behaviour when the owner is killed. The rule is written before measuring: any duplicate, or any pre-model wait that grows with model time, disqualifies; then the lowest p99 at one phone, which must stay under 10 ms. A gap smaller than the run-to-run spread counts as no difference.
Why experience: each design has a failure the first benchmark does not show, and you have to know it exists to test for it.

2. Depends on call 1 (only if A wins): commit durability of the claim.
Options: synchronous_commit on, or off for that one write inside a pipelined transaction. Off can lose a claim if the database crashes (worst case one extra model call). On costs a WAL flush before every model call.
A first probe on this machine gave 0.3 ms p50 / 1.6 ms p99 for the synced insert and 0.8 ms p50 for the "faster" variant, so I expect to keep it on. I measure it again under the 30-phone burst before deciding.
Why experience: knowing exactly what asynchronous commit can and cannot lose, and not applying a textbook optimisation unmeasured.

3. Depends on call 1 and on the phase 1 burst: lease length and takeover.
Too short, and an owner that is slow but alive is taken over, which is a second model call. Too long, and the retry misses a 5 s deadline. I set the lease from the heartbeat lateness measured under the 30-phone burst, add a fencing token, and test both sides with SIGSTOP and kill -9.
Alternative weighed: detecting a dead process through a session advisory lock. It is instant, but needs one direct session per process.
Why experience: a lease without fencing looks correct in every test that does not pause a process.

4. Depends on phase 1: what the metric should mean.
Redefine overhead_ms to start when the request arrives, or keep it comparable with stored history and add a second column. The size of the unseen part at burst decides whether it deserves its own number.

5. Depends on phases 2 and 5: whether to run more than one process at all once it is safe.
The gain from evenly loaded processes is weighed against what each process duplicates (connection pool, caches, embedding model). The probe suggests about 5 ms at the median against deadlines of 5 s and more, so the likely answer is one process by default, with the guard there for restarts and deploys. The numbers on camera decide.
```

### Workflow 1 of 4: Phases

```text
1. Instrument and baseline. I add a request-arrival timestamp (recv_ms), a test that counts database round trips before the model call, and a burst/retry harness. Output: a baseline table at 1, 10 and 30 phones on one process.

2. Break it with a second process. With the harness from phase 1: uvicorn --workers 4 (uneven load, worse tail), four evenly loaded processes (what more cores can buy), a retry storm across two processes (two model calls per tap, ids that do not exist), and a kill mid-ask (the ask id changes). Output: failing tests that pin each failure, and the numbers that say whether a second process is worth having.

3. Three guards, built and timed. Each candidate must turn the phase 2 tests green and is timed with the phase 1 harness against the phase 1 baseline. Output: a filled decision table and the chosen design.

4. Build the winner out. The lease length comes from the heartbeat lateness measured under the phase 1 burst. The migration is applied while the relay with the old in-memory guard serves harness traffic. The losing candidates are deleted. Output: the claim migration, the new ask path, green tests, updated plan and invariants.

5. Prove it. The same harness and tests, now as acceptance: 1,000 retried taps across four processes, kill and pause of the owning process, the budget at 1 and 30 phones, the Swift contract tests untouched, and one ask from the unchanged iPhone app in the Simulator whose owner I kill mid-answer.
```

### Workflow 2 of 4: Rising complexity

```text
Each phase adds one dimension the previous one did not have.

Phase 1 has one process and one question: how long does it take?
Phase 2 adds a second process, and correctness now depends on which process a retry reaches.
Phase 3 adds a design space: three mechanisms, two load shapes and two process counts, judged on latency, duplicates and connections at the same time. The design that is cheapest at one phone is the worst at thirty.
Phase 4 adds time and failure. An owner can die or merely stall, so the design needs a lease, a fencing token and a takeover that is neither too eager nor too late, and the schema has to change while requests are in flight.
Phase 5 puts all of it together: load, several processes, injected kills and pauses, and the real iOS client's own retry logic, checked against targets written down before phase 1.
```

### Workflow 3 of 4: Constraints and decisions

```text
All of these were written in the repository before this work.

Latency: relay time before the model call under 10 ms, everything except the model under 200 ms, user deadlines of 5, 10, 30 and 60 s. This decides that the guard may add one write but not a second round trip, and it bounds the lease by the 5 s tier.

Money: every model call is billed (about $0.03 to $0.11 per ask on the 10 to 60 s tiers), so a duplicate call is a cost defect. It also decides the method: every measurement uses the fake model, and the recording spends $0.

Invariants: exactly one database round trip before the model call; a retry never causes a second model call; applied migrations are never edited; only required data is stored; every model attempt leaves an llm_calls row.

Contract: two relays (Python on the Mac, Swift on the iPad) and the iOS app share one wire contract, so the fix may not add or change any request, event or field. This decides that other processes are served by polling inside the relay.

PostgreSQL limits: 10 pooled connections per process, max_connections 100, statement_timeout 5 s, and a 2 s lock_timeout for DDL. This decides that no design may hold a connection or a lock for the length of a model call.

Operations: the relay must survive a restart or a second process with no operator action, because the Mac sleeps and a hosted runtime overlaps old and new instances on every deploy.
```

### Workflow 4 of 4: Changes to your files

```text
Input: the AskRelay repository as it stands. The relay is 1,564 lines of Python with 19 passing tests and one migration, and it is correct with one process only.

After the recording:
- relay-py/app/main.py: a request-arrival stamp; the ask path claims its key in the one pre-model round trip and branches into owner, follower or replay; a lease heartbeat; the in-memory flight map remains only as the same-process fast path.
- relay-py/app/store.py: precheck() becomes claim(); finish_ask() is fenced by owner; the migration runner takes an advisory lock.
- relay-py/migrations/002_recv_ms.sql and 003_claims.sql (new): recv_ms, owner, lease_until and answer_event on asks.
- relay-py/app/config.py, llm.py, .env.example: fake-model delays from the environment; each process keeps its own provider connection warm.
- relay-py/bench/burst.py (new): the load harness.
- relay-py/tests/test_api.py and relay-py/tests/test_processes.py (new): round-trip count, two-process retry, kill and pause of the owner, fencing.
- docs/BUILD_PLAN.md and CLAUDE.md: the "one uvicorn worker" invariant is replaced, the ask path and schema sections describe the claim, the latency section gains a measured burst table, and the status section says what is and is not verified.
- ios/: unchanged on purpose. Its 10 tests are the proof that the contract did not move.

The losing candidates and the switch between them are deleted before the end.
```
