//! The model layer: an ask goes in, the answers come out first, then the final result.
//! Two backends: the fake model (tests, load runs) and Claude, over the Messages API.
//! It mirrors relay-py/app/llm/. The rules for Claude are in CLAUDE.md, "Claude API rules".

mod claude;
mod fake;
mod reply;

use std::{
    sync::Mutex,
    time::{Duration, Instant},
};

use axum::body::Bytes;
use serde_json::Value;
use tokio::sync::mpsc;

use crate::{app::Shared, config::Profile};

/** The model's last word on an ask. */
pub(crate) struct Final {
    pub(crate) status: &'static str, // ok | refused | error | timeout
    pub(crate) model: String,        // the model that served: it may differ from the one asked for
    pub(crate) data: Option<Value>,  // {"answers": [...], "reviews": [...], "issues": [...]}
    pub(crate) input_tokens: Option<i32>,
    pub(crate) output_tokens: Option<i32>,
    pub(crate) cost_usd: Option<f64>,
    pub(crate) error: Option<String>,
}

impl Final {
    /**
     * A call that gave no reply to use: no data, no tokens, no cost.
     *
     * The backends use it when a call goes wrong. `run_ask` uses it when it has cut a call that took too long, or when
     * a backend has ended without a last word. Wherever it was made, `outcome` turns its status into that of the ask,
     * and its text into what the user reads. `finish_ask` writes a row in `llm_calls` for it all the same, because
     * every attempt is recorded.
     *
     * Args:
     * - `status` (`&'static str`): refused, error or timeout.
     * - `model` (`&str`): the model that was asked.
     * - `error` (`String`): the reason, for `llm_calls` and for the user.
     *
     * Returns:
     * `Final`: the model's last word.
     */
    pub(crate) fn failed(status: &'static str, model: &str, error: String) -> Final {
        Final {
            status,
            model: model.to_string(),
            data: None,
            input_tokens: None,
            output_tokens: None,
            cost_usd: None,
            error: Some(error),
        }
    }
}

/** What a backend says while it works. */
pub(crate) enum Event {
    Answers(Vec<Value>), // as early as possible
    Final(Final),
}

/** What the model call needs. The photos, the note and the subject are never logged. */
pub(crate) struct Request {
    pub(crate) images: Vec<Bytes>,
    pub(crate) profile: Profile,
    pub(crate) note: Option<String>,
    pub(crate) subject: Option<String>,
}

/**
 * Sends the answers as early as possible, then the final result. Never panics, never logs content.
 *
 * Only `fake` and `anthropic` get here: asks for the other providers go to the Python relay. There is no time limit
 * here: `run_ask` cuts a call that goes on for too long.
 *
 * `run_ask` starts it as a task of its own and waits at the other end of the channel, a small queue between the two. So
 * one task reads the reply, while the other sends the events to the phone and keeps an eye on the clock. This one only
 * chooses the backend, `stream` in `claude.rs` or in `fake.rs`, and passes its last word on. When the time is up
 * `run_ask` stops it wherever it stands, and writes the last word itself with `Final.failed`. In the Python relay
 * `run_ask` reads from its `stream_answer` directly, without a second task.
 *
 * Args:
 * - `app` (`Shared`): the configuration and the HTTP client.
 * - `request` (`Request`): the photos, the profile, the note and the subject.
 * - `tx` (`mpsc::Sender<Event>`): at most one `Answers`, then always one `Final`.
 */
pub(crate) async fn stream_answer(app: Shared, request: Request, tx: mpsc::Sender<Event>) {
    let fin = match app.cfg.provider.as_str() {
        "anthropic" => claude::stream(&app, &request, &tx).await,
        _ => fake::stream(&app.cfg, &request, &tx).await,
    };
    let _ = tx.send(Event::Final(fin)).await;
}

/**
 * Opens or refreshes the connection to the provider, so an ask rarely pays a TLS handshake.
 *
 * Listing one model is free. At most one attempt every 20 s, and none with LLM_WARM=off or the fake
 * model. LLM_WARM=schema does no more than that here: only the Python relay has the schema compiled.
 * A failure here is not reported: the real call reports real errors.
 *
 * The start of the relay, a new session and every call of `/v1/warm` lead here, each time as a task on the side, so
 * that nobody waits for the provider. All of them share the time of the last attempt, behind a lock that is let go
 * before the request is sent. A whole class that opens the app together therefore causes one request. It goes out
 * through `api_call` and the HTTP client that the asks use as well, so the connection is open when the next photo
 * comes.
 *
 * Args:
 * - `app` (`Shared`): the HTTP client, the address and the key.
 */
pub(crate) async fn warm(app: Shared) {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    if !app.cfg.warm || app.cfg.provider != "anthropic" {
        return;
    }
    {
        let mut last = LAST.lock().unwrap();
        if last.is_some_and(|at| at.elapsed() < Duration::from_secs(20)) {
            return;
        }
        *last = Some(Instant::now());
    }
    let _ = claude::api_call(&app, reqwest::Method::GET, "/v1/models?limit=1").send().await;
}
