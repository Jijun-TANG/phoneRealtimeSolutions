//! The relay under test: started on the TEST database and bucket with the fake model, given its users, stopped.

use std::{path::PathBuf, process::Stdio, time::Duration};

use hmac::{Hmac, Mac};
use memchr::memmem;
use serde_json::Value;
use sha2::Sha256;
use sqlx::{PgPool, Row};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    process::{Child, Command},
};
use uuid::Uuid;

use crate::options::Opts;

/** The test database: for the relay under test, and for what this program reads and writes itself. */
pub(crate) const TEST_DB: &str = "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay_test";

/**
 * The folder of the repository this binary was built in.
 *
 * `start_relay` finds the programs of both relays below it, and `relay_log` the place for the log. The path is written
 * into this program when it is compiled, so it can be started from any folder of the same computer. The relay finds its
 * own files in the same way, with the `root` of `config.rs`.
 *
 * Returns:
 * `PathBuf`: where relay-rs and relay-py are.
 */
fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().expect("repository root").to_path_buf()
}

/**
 * Where the relay under test writes its log. Each start empties it.
 *
 * `start_relay` creates the file and points the error output of the relay at it, where the Rust relay writes one line
 * for each ask. `burst` reads it after `stop`, when no line can follow any more, and gives the text to `add_stages`. If
 * a relay does not come up, the reason stands in this file too.
 *
 * Returns:
 * `PathBuf`: a file in `target/`, outside Git.
 */
pub(crate) fn relay_log() -> PathBuf {
    root().join("relay-rs/target/burst-relay.log")
}

/**
 * What the relay under test and the tokens made here are signed with.
 *
 * Both sides need the same one: `start_relay` passes it to the relay as `RELAY_SECRET`, and `phones` signs the tokens
 * with it. If they differed, the relay would answer every phone with a 401. With `--relay none` nothing is passed on,
 * so the relay that is running already must have been started with this very value.
 *
 * Returns:
 * `String`: a value for tests only.
 */
fn secret() -> String {
    format!("test-secret-{}", "x".repeat(32)) // the same test secret as relay-py/tests
}

/**
 * Starts the relay under test with the test environment, and waits until it answers. Its log goes to a file.
 *
 * One that still does not answer after 200 tries, 200 ms apart, stops the program.
 *
 * `burst` calls it at the beginning of every run, `retry` only once, and `phones` follows when it returns. The relay
 * runs as a process of its own, so it shares the computer with this program but nothing else. Its settings come in
 * layers: the test values, then empty ones that switch off a developer's `.env`, then those of `--env`. After that
 * `http` asks for `/healthz` until a 200 comes back. The Rust relay answers there only when it holds the writer lock
 * and has loaded its memory. On a test database without the migrations it does not start at all, so the Python relay
 * must have been there before.
 *
 * Args:
 * - `o` (`&Opts`): which relay, its port, and the variables of `--env`, which win over the test environment.
 *
 * Returns:
 * `Option<Child>`: the process, killed when dropped. `None` with `--relay none`: it runs already, at `--base`.
 */
pub(crate) async fn start_relay(o: &Opts) -> Option<Child> {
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
        let mut c = Command::new(root.join("relay-py/.venv/bin/python"));
        c.args(["-m", "uvicorn", "app.main:app", "--port", &port, "--no-access-log", "--log-level", "warning"]);
        c.current_dir(root.join("relay-py"));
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
    for k in [
        "LLM_MODEL",
        "LLM_BASE_URL",
        "LLM_STRUCTURED",
        "REPLY_LANGUAGE",
        "PROFILE_5",
        "PROFILE_10",
        "PROFILE_30",
        "PROFILE_60",
        "FAKE_TTFA_S",
        "FAKE_REVIEW_S",
        "ASKS_VIA",
        "PYTHON_RELAY_URL",
    ] {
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

/**
 * Kills the relay under test and waits until it is gone, so that the next one finds the port and the lock free.
 *
 * For `burst` it is the step between reading the times of a run and reading its log, and for `retry` it is the last
 * one. The process is killed, not asked. Nothing is cut off by that, because `ask` has read `done` by then for every
 * ask, and the relay sends that only after storing the result. With `--relay none` there is no process to end, and that
 * relay runs on.
 *
 * Args:
 * - `child` (`Option<Child>`): what `start_relay` gave.
 */
pub(crate) async fn stop(child: Option<Child>) {
    if let Some(mut child) = child {
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
}

/**
 * Sends a small request with a body: sessions, health. Asks go through ask.rs.
 *
 * `start_relay` knocks at `/healthz` with it, and `phones` opens the sessions. Every call makes a new connection and
 * reads until the relay closes it. That is slow and simple, and it does not matter, because nothing of it is measured.
 * What is measured goes through `ask`, with a request that was built beforehand.
 *
 * Args:
 * - `base` (`&str`): host and port of the relay.
 * - `method` (`&str`): GET or POST.
 * - `path` (`&str`): the path.
 * - `headers` (`&[(&str, String)]`): besides Host, Connection and Content-Length.
 * - `body` (`&[u8]`): may be empty.
 *
 * Returns:
 * `std::io::Result<(u16, Vec<u8>)>`: the status, 0 when it cannot be read, and the raw body: chunk sizes are left in.
 */
async fn http(
    base: &str,
    method: &str,
    path: &str,
    headers: &[(&str, String)],
    body: &[u8],
) -> std::io::Result<(u16, Vec<u8>)> {
    let mut stream = TcpStream::connect(base).await?;
    let mut head =
        format!("{method} {path} HTTP/1.1\r\nHost: {base}\r\nConnection: close\r\nContent-Length: {}\r\n", body.len());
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

/**
 * Makes one user and one session per phone, the way a phone gets them.
 *
 * The user row is written as `app.pair` writes it, the session is opened through the relay.
 *
 * `burst` and `retry` call it when the relay answers and before the first ask. For one phone after the other it writes
 * the user into the test database, signs a token with `secret` as `Config.signature` would, and opens a session through
 * `http`. Because the session goes through the relay, the Rust relay has it in memory afterwards, together with the row
 * of the user, and the first ask waits for no query. `fire_rounds` gives each pair to one phone, while `retry` shares
 * them out over its taps.
 *
 * Args:
 * - `pool` (`&PgPool`): the test database.
 * - `base` (`&str`): host and port of the relay.
 * - `n` (`usize`): how many. The users are kept and used again by the next run.
 *
 * Returns:
 * `Vec<(String, Uuid)>`: the token and the session of each phone.
 */
pub(crate) async fn phones(pool: &PgPool, base: &str, n: usize) -> Vec<(String, Uuid)> {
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
        let (status, body) =
            http(base, "POST", "/v1/sessions", &headers, br#"{"device_label":"burst"}"#).await.expect("session");
        assert_eq!(status, 201, "POST /v1/sessions answered {status}");
        let start = body.iter().position(|b| *b == b'{').expect("json");
        let end = body.iter().rposition(|b| *b == b'}').expect("json");
        let json: Value = serde_json::from_slice(&body[start..=end]).expect("session json");
        out.push((token, Uuid::parse_str(json["session_id"].as_str().expect("session_id")).unwrap()));
    }
    out
}
