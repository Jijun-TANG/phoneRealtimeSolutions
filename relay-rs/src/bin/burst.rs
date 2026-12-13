//! Load generator and probes for the AskRelay relays.
//!
//!   burst  N phones hold an open connection, then each sends one complete ask at the same instant
//!   retry  the same Idempotency-Key again while the first ask is still running
//!   dbhop  the database round trip on its own: back to back, after idle, 30 at once
//!
//! It starts the relay under test itself, on the TEST database and bucket with the fake model,
//! so nothing it does can reach the development data or spend money. Results are read from
//! Postgres (`asks.pre_model_us`: request headers in -> model call starts), which both relays write.
//! For the Rust relay `burst` also says where that time went, stage by stage: `stages=` in its log.
//!
//!   cargo run --release --bin burst -- burst --relay python --phones 30 --runs 3
//!   cargo run --release --bin burst -- retry --relay rust --taps 1000
//!   cargo run --release --bin burst -- dbhop

use std::{
    collections::HashSet,
    path::PathBuf,
    process::Stdio,
    sync::Arc,
    time::{Duration, Instant},
};

use hmac::{Hmac, Mac};
use memchr::memmem;
use serde_json::Value;
use sha2::Sha256;
use sqlx::{postgres::PgPoolOptions, PgPool, Row};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    process::{Child, Command},
    sync::{Barrier, Semaphore},
};
use uuid::Uuid;

const TEST_DB: &str = "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay_test";
const BOUNDARY: &str = "askrelay-burst-7f3a9c";
const PRECHECK: &str = "select (select row_to_json(s) from (select id, subject, ended_at from sessions \
     where id = $1 and user_id = $2) s) as session, \
     (select row_to_json(a) from (select a.id, a.status, s.user_id from asks a \
     join sessions s on s.id = a.session_id where a.client_id = $3) a) as ask";

struct Opts {
    mode: String,
    relay: String, // python | rust | none (already running at --base)
    base: String,
    phones: usize,
    rounds: usize,
    runs: usize,
    size: usize,
    idle_ms: u64,
    taps: usize,
    gap_ms: u64,
    model_ms: u64,
    threads: Option<usize>,
    env: Vec<(String, String)>,
}

fn opts() -> Opts {
    let mut o = Opts {
        mode: String::new(),
        relay: "python".into(),
        base: "127.0.0.1:8790".into(),
        phones: 30,
        rounds: 12,
        runs: 3,
        size: 300_000,
        idle_ms: 900,
        taps: 200,
        gap_ms: 300,
        model_ms: 1000,
        threads: None,
        env: Vec::new(),
    };
    let mut args = std::env::args().skip(1);
    o.mode = args.next().unwrap_or_default();
    while let Some(flag) = args.next() {
        let mut value = || args.next().unwrap_or_else(|| panic!("{flag} needs a value"));
        match flag.as_str() {
            "--relay" => o.relay = value(),
            "--base" => o.base = value(),
            "--phones" => o.phones = value().parse().expect("--phones"),
            "--rounds" => o.rounds = value().parse().expect("--rounds"),
            "--runs" => o.runs = value().parse().expect("--runs"),
            "--size" => o.size = value().parse().expect("--size"),
            "--idle-ms" => o.idle_ms = value().parse().expect("--idle-ms"),
            "--taps" => o.taps = value().parse().expect("--taps"),
            "--gap-ms" => o.gap_ms = value().parse().expect("--gap-ms"),
            "--model-ms" => o.model_ms = value().parse().expect("--model-ms"),
            "--threads" => o.threads = Some(value().parse().expect("--threads")),
            "--env" => {
                let pair = value();
                let (k, v) = pair.split_once('=').expect("--env KEY=VALUE");
                o.env.push((k.to_string(), v.to_string()));
            }
            other => panic!("unknown option {other}"),
        }
    }
    o
}

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().expect("repository root").to_path_buf()
}

fn relay_log() -> PathBuf {
    root().join("relay-rs/target/burst-relay.log")
}

/// Adds `body:1834,auth:3,…` (microseconds, relay-rs/src/timing.rs) of each measured ask to its
/// stage, in milliseconds. The Python relay logs no stages: nothing is added.
fn add_stages(log: &str, asks: &HashSet<String>, stages: &mut Vec<(String, Vec<f64>)>) {
    for line in log.lines() {
        let field = |name: &str| line.split(' ').find_map(|word| word.strip_prefix(name));
        let (Some(id), Some(laps)) = (field("ask="), field("stages=")) else { continue };
        if !asks.contains(id) {
            continue; // a warm-up round
        }
        for (name, us) in laps.split(',').filter_map(|lap| lap.split_once(':')) {
            let Ok(us) = us.parse::<f64>() else { continue };
            match stages.iter_mut().find(|(stage, _)| stage == name) {
                Some((_, all)) => all.push(us / 1000.0),
                None => stages.push((name.to_string(), vec![us / 1000.0])),
            }
        }
    }
}

fn secret() -> String {
    format!("test-secret-{}", "x".repeat(32)) // the same test secret as relay/tests
}

fn pct(xs: &mut [f64], p: f64) -> f64 {
    if xs.is_empty() {
        return f64::NAN;
    }
    xs.sort_by(|a, b| a.partial_cmp(b).unwrap());
    xs[((p / 100.0) * (xs.len() - 1) as f64).round() as usize]
}

fn median(mut xs: Vec<f64>) -> f64 {
    pct(&mut xs, 50.0)
}

/// Start the relay under test with the test environment. Its output goes to a log file.
async fn start_relay(o: &Opts) -> Option<Child> {
    if o.relay == "none" {
        return None;
    }
    let root = root();
    let port = o.base.rsplit(':').next().unwrap().to_string();
    let log = std::fs::File::create(relay_log()).expect("log file");
    let mut cmd = if o.relay == "rust" {
        let mut c = Command::new(root.join("relay-rs/target/release/relay-rs"));
        c.current_dir(&root);
        c
    } else {
        let mut c = Command::new(root.join("relay/.venv/bin/python"));
        c.args(["-m", "uvicorn", "app.main:app", "--port", &port, "--no-access-log", "--log-level", "warning"]);
        c.current_dir(root.join("relay"));
        c
    };
    for (k, v) in [
        ("RELAY_SECRET", secret()),
        ("DATABASE_URL", TEST_DB.to_string()),
        ("S3_BUCKET", "askrelay-test".into()),
        ("LLM_PROVIDER", "fake".into()),
        ("EMBED_MODEL", "fake".into()),
        ("LLM_WARM", "off".into()),
        ("PRACTICE_SCOPE", "own".into()),
        ("PORT", port),
    ] {
        cmd.env(k, v);
    }
    // Empty = "not set": a developer's .env decides neither the model nor the routing of a measurement.
    for k in ["LLM_MODEL", "LLM_BASE_URL", "LLM_STRUCTURED", "REPLY_LANGUAGE", "PROFILE_5", "PROFILE_10",
              "PROFILE_30", "PROFILE_60", "FAKE_TTFA_S", "FAKE_REVIEW_S", "ASKS_VIA", "PYTHON_RELAY_URL"] {
        cmd.env(k, "");
    }
    for (k, v) in &o.env {
        cmd.env(k, v);
    }
    let child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(log))
        .kill_on_drop(true)
        .spawn()
        .unwrap_or_else(|e| panic!("cannot start the {} relay: {e}", o.relay));
    for _ in 0..200 {
        if let Ok((200, _)) = http(&o.base, "GET", "/healthz", &[], b"").await {
            return Some(child);
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    panic!("the {} relay did not answer /healthz: see relay-rs/target/burst-relay.log", o.relay);
}

async fn stop(child: Option<Child>) {
    if let Some(mut child) = child {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}

/// A small request with a body: sessions, health. Asks go through `ask()`.
async fn http(base: &str, method: &str, path: &str, headers: &[(&str, String)], body: &[u8]) -> std::io::Result<(u16, Vec<u8>)> {
    let mut stream = TcpStream::connect(base).await?;
    let mut head = format!("{method} {path} HTTP/1.1\r\nHost: {base}\r\nConnection: close\r\nContent-Length: {}\r\n", body.len());
    for (name, value) in headers {
        head.push_str(&format!("{name}: {value}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    let mut buf = Vec::new();
    stream.read_to_end(&mut buf).await?;
    let status = buf.get(9..12).and_then(|c| std::str::from_utf8(c).ok()).and_then(|c| c.parse().ok()).unwrap_or(0);
    let split = memmem::find(&buf, b"\r\n\r\n").map(|i| i + 4).unwrap_or(buf.len());
    Ok((status, buf[split..].to_vec()))
}

/// One user and one session per phone, created the way a phone gets them: the user row as
/// `app.pair` writes it, the session through the relay.
async fn phones(pool: &PgPool, base: &str, n: usize) -> Vec<(String, Uuid)> {
    let mut out = Vec::new();
    for i in 0..n {
        let user = sqlx::query(
            "insert into users (name) values ($1) on conflict (name) do update set revoked_at = null returning id, token_version",
        )
        .bind(format!("burst{i}"))
        .fetch_one(pool)
        .await
        .expect("user");
        let (uid, version): (Uuid, i32) = (user.get("id"), user.get("token_version"));
        let mut mac = Hmac::<Sha256>::new_from_slice(secret().as_bytes()).unwrap();
        mac.update(format!("{uid}:{version}").as_bytes());
        let token = format!("{}.{}", uid.simple(), hex::encode(mac.finalize().into_bytes()));
        let headers = [("Authorization", format!("Bearer {token}")), ("Content-Type", "application/json".to_string())];
        let (status, body) = http(base, "POST", "/v1/sessions", &headers, br#"{"device_label":"burst"}"#).await.expect("session");
        assert_eq!(status, 201, "POST /v1/sessions answered {status}");
        let start = body.iter().position(|b| *b == b'{').expect("json");
        let end = body.iter().rposition(|b| *b == b'}').expect("json");
        let json: Value = serde_json::from_slice(&body[start..=end]).expect("session json");
        out.push((token, Uuid::parse_str(json["session_id"].as_str().expect("session_id")).unwrap()));
    }
    out
}

fn photo(size: usize) -> Vec<u8> {
    let mut photo = vec![0xff, 0xd8, 0xff, 0xe0];
    let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
    while photo.len() < size {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        photo.extend_from_slice(&x.to_le_bytes());
    }
    photo
}

fn ask_request(base: &str, session: Uuid, token: &str, key: Uuid, photo: &[u8], note: Option<&str>) -> Vec<u8> {
    let mut body = Vec::with_capacity(photo.len() + 640);
    body.extend_from_slice(format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n10\r\n").as_bytes());
    if let Some(note) = note {
        body.extend_from_slice(format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n{note}\r\n").as_bytes());
    }
    body.extend_from_slice(
        format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"images\"; filename=\"q.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n").as_bytes(),
    );
    body.extend_from_slice(photo);
    body.extend_from_slice(format!("\r\n--{BOUNDARY}--\r\n").as_bytes());
    let mut out = format!(
        "POST /v1/sessions/{session}/asks HTTP/1.1\r\nHost: {base}\r\nAuthorization: Bearer {token}\r\nIdempotency-Key: {key}\r\n\
         X-Client-Prep-Ms: 30\r\nContent-Type: multipart/form-data; boundary={BOUNDARY}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )
    .into_bytes();
    out.extend_from_slice(&body);
    out
}

/// The value of a string field in the last SSE `done` event, whatever the JSON spacing.
fn done_field(buf: &[u8], name: &str) -> Option<String> {
    let done = memmem::rfind(buf, b"event: done")?;
    let key = format!("\"{name}\"");
    let at = done + memmem::find(&buf[done..], key.as_bytes())? + key.len();
    let open = at + buf[at..].iter().position(|b| *b == b'"')? + 1;
    let close = open + buf[open..].iter().position(|b| *b == b'"')?;
    Some(String::from_utf8_lossy(&buf[open..close]).into_owned())
}

struct Reply {
    ask_id: Option<String>,
    status: Option<String>,
}

/// Send one ask on an open connection and read the stream to its `done` event.
async fn ask(mut stream: TcpStream, request: Vec<u8>) -> Reply {
    if stream.write_all(&request).await.is_err() {
        return Reply { ask_id: None, status: None };
    }
    let (mut buf, mut chunk) = (Vec::new(), vec![0u8; 16 * 1024]);
    loop {
        let n = stream.read(&mut chunk).await.unwrap_or(0);
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        if memmem::find(&buf, b"event: done").is_some() && buf.ends_with(b"\n\n") {
            break;
        }
    }
    Reply { ask_id: done_field(&buf, "ask_id"), status: done_field(&buf, "status") }
}

async fn burst(o: &Opts, pool: &PgPool) {
    let photo = Arc::new(photo(o.size));
    let (mut p50s, mut p95s, mut p99s) = (Vec::new(), Vec::new(), Vec::new());
    let mut stages = Vec::new();
    println!(
        "burst: {} relay, {} phone(s) at once x {} rounds x {} runs, {} KB photo{}",
        o.relay, o.phones, o.rounds, o.runs, o.size / 1000,
        o.env.iter().map(|(k, v)| format!(", {k}={v}")).collect::<String>()
    );
    for run in 1..=o.runs {
        let relay = start_relay(o).await;
        let who = phones(pool, &o.base, o.phones).await;
        let (mut keys, mut asks, mut failures) = (Vec::new(), HashSet::new(), 0usize);
        for round in 0..o.rounds + 2 {
            let barrier = Arc::new(Barrier::new(o.phones));
            let mut handles = Vec::new();
            for (token, session) in &who {
                let key = Uuid::new_v4();
                let request = ask_request(&o.base, *session, token, key, &photo, None);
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
                keys.push(key);
                if reply.status.as_deref() != Some("answered") {
                    failures += 1;
                }
                asks.extend(reply.ask_id);
            }
            tokio::time::sleep(Duration::from_millis(o.idle_ms)).await;
        }
        tokio::time::sleep(Duration::from_millis(400)).await;
        let rows = sqlx::query("select pre_model_us, overhead_ms from asks where client_id = any($1)")
            .bind(&keys[..])
            .fetch_all(pool)
            .await
            .expect("results");
        let mut pre: Vec<f64> = rows.iter().filter_map(|r| r.get::<Option<i32>, _>("pre_model_us")).map(|us| f64::from(us) / 1000.0).collect();
        let mut handler: Vec<f64> = rows.iter().filter_map(|r| r.get::<Option<i32>, _>("overhead_ms")).map(f64::from).collect();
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
    let range = |xs: &[f64]| format!("{:.1}-{:.1}", xs.iter().cloned().fold(f64::MAX, f64::min), xs.iter().cloned().fold(f64::MIN, f64::max));
    println!(
        "  median of runs: p50 {:.1}  p95 {:.1}  p99 {:.1} ms   | range over runs: p50 {}  p95 {}  p99 {}",
        median(p50s.clone()), median(p95s.clone()), median(p99s.clone()), range(&p50s), range(&p95s), range(&p99s)
    );
    if !stages.is_empty() {
        println!("  where the time went, every run together (percentiles of each stage on its own: they do not add up)");
    }
    for (stage, mut ms) in stages {
        println!("    {stage:<7} p50 {:8.3}  p95 {:8.3}  p99 {:8.3} ms", pct(&mut ms, 50.0), pct(&mut ms, 95.0), pct(&mut ms, 99.0));
    }
}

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

/// The pre-model check on its own, from a fast client: what one database round trip costs.
async fn dbhop() {
    for (at_once, idle_ms, rounds) in [(1usize, 0u64, 300usize), (1, 1000, 25), (30, 0, 40), (30, 1000, 20)] {
        let pool = PgPoolOptions::new().max_connections(30).min_connections(30).test_before_acquire(false).connect(TEST_DB).await.expect("postgres");
        for _ in 0..3 {
            let mut warm = Vec::new();
            for _ in 0..30 {
                let pool = pool.clone();
                warm.push(tokio::spawn(async move {
                    sqlx::query(PRECHECK).bind(Uuid::new_v4()).bind(Uuid::new_v4()).bind(Uuid::new_v4()).fetch_one(&pool).await.unwrap();
                }));
            }
            for handle in warm {
                handle.await.unwrap();
            }
        }
        let mut each = Vec::new();
        for _ in 0..rounds {
            tokio::time::sleep(Duration::from_millis(idle_ms)).await;
            let mut handles = Vec::new();
            for _ in 0..at_once {
                let pool = pool.clone();
                handles.push(tokio::spawn(async move {
                    let t0 = Instant::now();
                    sqlx::query(PRECHECK).bind(Uuid::new_v4()).bind(Uuid::new_v4()).bind(Uuid::new_v4()).fetch_one(&pool).await.unwrap();
                    t0.elapsed().as_secs_f64() * 1000.0
                }));
            }
            for handle in handles {
                each.push(handle.await.unwrap());
            }
        }
        println!(
            "dbhop: {at_once:>2} round trip(s) at once, {idle_ms:>4} ms idle before each: p50 {:.2}  p95 {:.2}  p99 {:.2} ms",
            pct(&mut each, 50.0), pct(&mut each, 95.0), pct(&mut each, 99.0)
        );
        pool.close().await;
    }
}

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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stages_are_read_from_the_log_for_the_measured_asks_only() {
        let log = "relay-rs: single-writer lock held\n\
                   ask user=a ask=warm-up deadline=10s stages=body:9000,auth:9\n\
                   ask user=a ask=one deadline=10s stages=body:1500,auth:2\n\
                   ask one: photo 1 not stored\n\
                   ask user=b ask=two deadline=10s stages=body:500,auth:4\n";
        let mut stages = Vec::new();
        add_stages(log, &HashSet::from(["one".to_string(), "two".to_string()]), &mut stages);
        assert_eq!(stages, vec![("body".to_string(), vec![1.5, 0.5]), ("auth".to_string(), vec![0.002, 0.004])]);
    }
}
