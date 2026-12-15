//! Load generator and probes for the AskRelay relays.
//!
//!   burst  N phones hold an open connection, then each sends one complete ask at the same instant
//!   retry  the same Idempotency-Key again while the first ask is still running
//!   dbhop  the database round trip on its own: back to back, after idle, 30 at once
//!
//! It starts the relay under test itself, on the TEST database and bucket with the fake model,
//! so nothing it does can reach the development data or spend money, unless `--env` sets another database or
//! provider. Results are read from Postgres (`asks.pre_model_us`: request headers in -> model call starts), which
//! both relays write.
//! For the Rust relay `burst` also says where that time went, stage by stage: `stages=` in its log.
//!
//!   cargo run --release --bin burst -- burst --relay python --phones 30 --runs 3
//!   cargo run --release --bin burst -- retry --relay rust --taps 1000
//!   cargo run --release --bin burst -- dbhop

mod ask;
mod options;
mod relay;
mod stats;

use std::{
    collections::HashSet,
    sync::Arc,
    time::{Duration, Instant},
};

use sqlx::{postgres::PgPoolOptions, PgPool, Row};
use tokio::{
    net::TcpStream,
    sync::{Barrier, Semaphore},
};
use uuid::Uuid;

use crate::{
    ask::{ask, ask_request, photo},
    options::{opts, Opts},
    relay::{phones, relay_log, start_relay, stop, TEST_DB},
    stats::{add_stages, median, pct},
};

/** What the Python relay asks the database before a model call: `precheck` in relay-py/app/store/asks.py. */
const PRECHECK: &str = "select (select row_to_json(s) from (select id, subject, ended_at from sessions \
     where id = $1 and user_id = $2) s) as session, \
     (select row_to_json(a) from (select a.id, a.status, s.user_id from asks a \
     join sessions s on s.id = a.session_id where a.client_id = $3) a) as ask";

/**
 * Runs the mode named first on the command line, or prints the usage.
 *
 * It builds the runtime itself, because `--threads` decides how many threads send the load.
 *
 * Somebody starts it by hand, in a terminal. `opts` reads the command line first, because the number of threads must be
 * known before the runtime is built, the engine that runs all the tasks. For `burst` and `retry` it opens a few
 * connections to the test database, with which they make users and read results, while `dbhop` opens its own. The relay
 * that is measured is another process: this program sends it requests and reads what it has stored.
 */
fn main() {
    let o = opts();
    let mut builder = tokio::runtime::Builder::new_multi_thread();
    builder.enable_all();
    if let Some(threads) = o.threads {
        builder.worker_threads(threads);
    }
    builder.build().expect("runtime").block_on(async {
        match o.mode.as_str() {
            "dbhop" => dbhop().await,
            "burst" | "retry" => {
                let pool = PgPoolOptions::new().max_connections(4).connect(TEST_DB).await.expect("postgres (docker compose up -d)");
                if o.mode == "burst" { burst(&o, &pool).await } else { retry(&o, &pool).await }
            }
            _ => eprintln!("usage: burst <burst|retry|dbhop> [--relay python|rust|none] [--phones N] [--rounds N] [--runs N] \
                            [--size BYTES] [--idle-ms MS] [--taps N] [--gap-ms MS] [--model-ms MS] [--threads N] [--env KEY=VALUE]..."),
        }
    });
}

// -------------------------------------------------------------------------------- burst

/** The asks of one run that count: the warm-up rounds are left out. */
#[derive(Default)]
struct Fired {
    keys: Vec<Uuid>,
    asks: HashSet<String>, // their ids, as the relay gave them
    failures: usize,       // any status but `answered`: a late answer counts too
}

/**
 * Sends every round of a run: all phones at the same instant, then a pause. Two rounds come first to warm up, and
 * do not count.
 *
 * `burst` calls it once in each run, when `start_relay` has a relay ready and `phones` has given everybody a token and
 * a session. In every round each phone is a task that connects and then waits at a barrier, a gate that opens when the
 * last one has arrived. So all requests start at the same instant, like a class that taps together. The pause after a
 * round leaves the relay idle, as it is between two questions of a quiz. Afterwards the keys lead `stored_times` to the
 * rows, and the ids lead `add_stages` to the lines of the log.
 *
 * Args:
 * - `o` (`&Opts`): how many rounds, and the pause between them.
 * - `who` (`&[(String, Uuid)]`): the token and the session of each phone.
 * - `photo` (`&[u8]`): the photo every ask carries.
 *
 * Returns:
 * `Fired`: the asks to measure.
 */
async fn fire_rounds(o: &Opts, who: &[(String, Uuid)], photo: &[u8]) -> Fired {
    let mut fired = Fired::default();
    for round in 0..o.rounds + 2 {
        let barrier = Arc::new(Barrier::new(o.phones));
        let mut handles = Vec::new();
        for (token, session) in who {
            let key = Uuid::new_v4();
            let request = ask_request(&o.base, *session, token, key, photo, None);
            let (barrier, base) = (barrier.clone(), o.base.clone());
            handles.push(tokio::spawn(async move {
                let stream = TcpStream::connect(&base).await.expect("connect");
                stream.set_nodelay(true).ok();
                barrier.wait().await; // every phone is connected and idle: fire together
                (key, ask(stream, request).await)
            }));
        }
        for handle in handles {
            let (key, reply) = handle.await.unwrap();
            if round < 2 {
                continue; // two rounds to warm pools, caches and prepared statements
            }
            fired.keys.push(key);
            if reply.status.as_deref() != Some("answered") {
                fired.failures += 1;
            }
            fired.asks.extend(reply.ask_id);
        }
        tokio::time::sleep(Duration::from_millis(o.idle_ms)).await;
    }
    fired
}

/**
 * What the relay stored about the asks of a run.
 *
 * After the last round and a short pause, `burst` asks here for the results of the run. The relay under test has
 * measured these times itself and stored them with the pending row of each ask, so the clock of this program plays no
 * part. Both relays fill the same two columns, which makes them comparable. `burst` then passes the lists to `pct`.
 *
 * Args:
 * - `pool` (`&PgPool`): the test database.
 * - `keys` (`&[Uuid]`): the Idempotency-Keys of the asks.
 *
 * Returns:
 * `(Vec<f64>, Vec<f64>)`: request in to model call, and the handler's part of it, in milliseconds.
 */
async fn stored_times(pool: &PgPool, keys: &[Uuid]) -> (Vec<f64>, Vec<f64>) {
    let rows = sqlx::query("select pre_model_us, overhead_ms from asks where client_id = any($1)")
        .bind(keys)
        .fetch_all(pool)
        .await
        .expect("results");
    (
        rows.iter().filter_map(|r| r.get::<Option<i32>, _>("pre_model_us")).map(|us| f64::from(us) / 1000.0).collect(),
        rows.iter().filter_map(|r| r.get::<Option<i32>, _>("overhead_ms")).map(f64::from).collect(),
    )
}

/**
 * N phones at once, round after round, run after run: the time from request in to model call. Each run has a relay
 * of its own.
 *
 * `main` calls it for the mode of the same name. A run always takes the same steps: `start_relay`, `phones`,
 * `fire_rounds`, `stored_times`, and then `stop`. After a run of the Rust relay it also gives the log to `add_stages`,
 * whose list grows from run to run. Runs never overlap, only the phones inside one round work at the same time. The
 * last lines hold the runs against each other, with `median` and the range, because a single run can be an accident.
 *
 * Args:
 * - `o` (`&Opts`): phones, rounds, runs, and the relay under test.
 * - `pool` (`&PgPool`): the test database.
 */
async fn burst(o: &Opts, pool: &PgPool) {
    let photo = photo(o.size);
    let (mut p50s, mut p95s, mut p99s) = (Vec::new(), Vec::new(), Vec::new());
    let mut stages = Vec::new();
    println!(
        "burst: {} relay, {} phone(s) at once x {} rounds x {} runs, {} KB photo{}",
        o.relay,
        o.phones,
        o.rounds,
        o.runs,
        o.size / 1000,
        o.env.iter().map(|(k, v)| format!(", {k}={v}")).collect::<String>()
    );
    for run in 1..=o.runs {
        let relay = start_relay(o).await;
        let who = phones(pool, &o.base, o.phones).await;
        let Fired { keys, asks, failures } = fire_rounds(o, &who, &photo).await;
        tokio::time::sleep(Duration::from_millis(400)).await;
        let (mut pre, mut handler) = stored_times(pool, &keys).await;
        let (a, b, c) = (pct(&mut pre, 50.0), pct(&mut pre, 95.0), pct(&mut pre, 99.0));
        println!(
            "  run {run}: request in -> model call  p50 {a:5.1}  p95 {b:5.1}  p99 {c:5.1} ms   (handler part: p50 {:4.1}  p99 {:4.1})   asks {}  failures {failures}",
            pct(&mut handler, 50.0), pct(&mut handler, 99.0), pre.len()
        );
        p50s.push(a);
        p95s.push(b);
        p99s.push(c);
        stop(relay).await;
        if o.relay == "rust" {
            add_stages(&std::fs::read_to_string(relay_log()).unwrap_or_default(), &asks, &mut stages);
        }
    }
    let range = |xs: &[f64]| {
        format!("{:.1}-{:.1}", xs.iter().cloned().fold(f64::MAX, f64::min), xs.iter().cloned().fold(f64::MIN, f64::max))
    };
    println!(
        "  median of runs: p50 {:.1}  p95 {:.1}  p99 {:.1} ms   | range over runs: p50 {}  p95 {}  p99 {}",
        median(p50s.clone()),
        median(p95s.clone()),
        median(p99s.clone()),
        range(&p50s),
        range(&p95s),
        range(&p99s)
    );
    if !stages.is_empty() {
        println!(
            "  where the time went, every run together (percentiles of each stage on its own: they do not add up)"
        );
    }
    for (stage, mut ms) in stages {
        println!(
            "    {stage:<7} p50 {:8.3}  p95 {:8.3}  p99 {:8.3} ms",
            pct(&mut ms, 50.0),
            pct(&mut ms, 95.0),
            pct(&mut ms, 99.0)
        );
    }
}

// -------------------------------------------------------------------------------- retry

/**
 * Every tap sent twice with one key, the second while the first still runs: one model call, one ask id.
 *
 * `main` calls it for the mode of the same name, which puts one promise under load: a key never costs two model calls.
 * After `start_relay` and `phones` it starts one task for each tap, and a semaphore, a counter of free places, lets
 * only as many work at once as there are phones. In each of them the first request goes out in a task of its own, and
 * after the gap the same bytes follow on a second connection. The relay should let the second one join the flight of
 * the first. At the end the rows in `llm_calls` are counted for each key: two rows would mean two model calls.
 *
 * Args:
 * - `o` (`&Opts`): taps, the gap between the two requests, how long the model takes.
 * - `pool` (`&PgPool`): the test database.
 */
async fn retry(o: &Opts, pool: &PgPool) {
    let relay = start_relay(o).await;
    let who = phones(pool, &o.base, 20.min(o.taps)).await;
    let photo = Arc::new(photo(o.size));
    let note = Arc::new(format!("fake:ttfa={:.3},review=0.05", o.model_ms as f64 / 1000.0));
    let limit = Arc::new(Semaphore::new(who.len()));
    let mut handles = Vec::new();
    for tap in 0..o.taps {
        let (token, session) = who[tap % who.len()].clone();
        let (photo, note, base, limit, gap) = (photo.clone(), note.clone(), o.base.clone(), limit.clone(), o.gap_ms);
        handles.push(tokio::spawn(async move {
            let _slot = limit.acquire_owned().await.unwrap();
            let key = Uuid::new_v4();
            let request = ask_request(&base, session, &token, key, &photo, Some(&note));
            let first = tokio::spawn({
                let (base, request) = (base.clone(), request.clone());
                async move { ask(TcpStream::connect(&base).await.expect("connect"), request).await }
            });
            tokio::time::sleep(Duration::from_millis(gap)).await; // the first ask is still running
            let second = ask(TcpStream::connect(&base).await.expect("connect"), request).await;
            (key, first.await.unwrap(), second)
        }));
    }
    let (mut keys, mut different, mut failed) = (Vec::new(), 0usize, 0usize);
    for handle in handles {
        let (key, a, b) = handle.await.unwrap();
        keys.push(key);
        if a.ask_id.is_none() || a.ask_id != b.ask_id {
            different += 1;
        }
        if a.status.as_deref() != Some("answered") || b.status.as_deref() != Some("answered") {
            failed += 1;
        }
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let rows = sqlx::query(
        "select a.client_id, count(c.id) as calls from asks a left join llm_calls c on c.ask_id = a.id \
         where a.client_id = any($1) group by 1",
    )
    .bind(&keys[..])
    .fetch_all(pool)
    .await
    .expect("results");
    let calls: i64 = rows.iter().map(|r| r.get::<i64, _>("calls")).sum();
    let twice = rows.iter().filter(|r| r.get::<i64, _>("calls") > 1).count();
    println!(
        "retry: {} relay, {} taps, each sent again after {} ms while a {} ms model call was running",
        o.relay, o.taps, o.gap_ms, o.model_ms
    );
    println!("  model calls stored: {calls} for {} taps   keys with two model calls: {twice}", o.taps);
    println!("  taps whose two streams disagree on ask_id: {different}   taps not answered on both streams: {failed}");
    stop(relay).await;
}

// -------------------------------------------------------------------------------- dbhop

/**
 * The pre-model check, several at the same instant.
 *
 * `dbhop` calls it in every round, the first few times only to warm the connections. Each check is a task of its own
 * and borrows its own connection, so thirty of them are really under way together. The query stands for the one that
 * the Python relay waits for before a model call (`precheck`), here with ids that do not exist. The Rust relay never
 * sends it, because it finds the answer in memory, and numbers like these are the reason.
 *
 * Args:
 * - `pool` (`&PgPool`): its connections are open already.
 * - `at_once` (`usize`): how many.
 *
 * Returns:
 * `Vec<f64>`: what each one took, in milliseconds.
 */
async fn prechecks(pool: &PgPool, at_once: usize) -> Vec<f64> {
    let mut handles = Vec::new();
    for _ in 0..at_once {
        let pool = pool.clone();
        handles.push(tokio::spawn(async move {
            let t0 = Instant::now();
            sqlx::query(PRECHECK)
                .bind(Uuid::new_v4())
                .bind(Uuid::new_v4())
                .bind(Uuid::new_v4())
                .fetch_one(&pool)
                .await
                .unwrap();
            t0.elapsed().as_secs_f64() * 1000.0
        }));
    }
    let mut each = Vec::new();
    for handle in handles {
        each.push(handle.await.unwrap());
    }
    each
}

/**
 * The pre-model check on its own, from a fast client: what one database round trip costs.
 *
 * `main` calls it for the mode of the same name, the only one that needs no relay. It goes through several situations
 * in turn: one check or thirty at once, without a pause or after a second of rest. For each of them it opens a pool of
 * connections, warms them with `prechecks`, measures, and closes the pool, so that no situation profits from the one
 * before. The difference between the busy and the rested numbers is what a test without pauses never shows.
 */
async fn dbhop() {
    for (at_once, idle_ms, rounds) in [(1usize, 0u64, 300usize), (1, 1000, 25), (30, 0, 40), (30, 1000, 20)] {
        let pool = PgPoolOptions::new()
            .max_connections(30)
            .min_connections(30)
            .test_before_acquire(false)
            .connect(TEST_DB)
            .await
            .expect("postgres");
        for _ in 0..3 {
            prechecks(&pool, 30).await; // warm every connection
        }
        let mut each = Vec::new();
        for _ in 0..rounds {
            tokio::time::sleep(Duration::from_millis(idle_ms)).await;
            each.extend(prechecks(&pool, at_once).await);
        }
        println!(
            "dbhop: {at_once:>2} round trip(s) at once, {idle_ms:>4} ms idle before each: p50 {:.2}  p95 {:.2}  p99 {:.2} ms",
            pct(&mut each, 50.0), pct(&mut each, 95.0), pct(&mut each, 99.0)
        );
        pool.close().await;
    }
}
