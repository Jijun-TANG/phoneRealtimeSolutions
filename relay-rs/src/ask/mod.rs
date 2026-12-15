//! The ask path: POST /v1/sessions/{id}/asks, answered as a Server-Sent Events stream.
//! The same contract as the Python relay: docs/BUILD_PLAN.md §4.3 and §6.
//!
//! This file is the route: it reads the request, then joins, replays or runs the ask (run.rs).

mod flight;
mod form;
mod questions;
mod run;

use std::{sync::Arc, time::Instant};

use axum::{
    body::Bytes,
    extract::{Extension, Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use uuid::Uuid;

pub(crate) use self::flight::Flight;
use self::{
    flight::sse,
    form::parse_multipart,
    run::{replay, run_ask, Ask},
};
use crate::{
    app::{error, Arrival, KeyState, SessionInfo, Shared},
    auth::{current_user, Denied, User},
    store,
    timing::Stopwatch,
};

/** What happens to a request for an ask. */
enum Decision {
    Join(Arc<Flight>),
    Replay(Arc<Flight>),
    Run { flight: Arc<Flight>, subject: Option<String> },
    Refuse(Response),
}

/**
 * What a key this relay knows already decides: join the running ask, replay the stored one, or refuse.
 *
 * A key belongs to the user who sent it first: nobody else may join, replay or run its ask.
 *
 * `decide` asks it at the beginning, where a key that runs or is settled ends the matter at once. It asks again just
 * before it makes a new flight, because another request may have taken the key in between. Both times the lock on the
 * keys is held while it looks. It changes nothing and waits for nothing: `create_ask` acts on what it says. The session
 * named in the path plays no part, so a settled ask is replayed even after its session has ended.
 *
 * Args:
 * - `state` (`Option<&KeyState>`): what memory holds under the key.
 * - `user` (`Uuid`): who asks.
 *
 * Returns:
 * `Option<Decision>`: `None` for an ask to run: a new key, one whose ask failed, or one left pending, by a relay that
 * died or could not store the result.
 */
fn settled(state: Option<&KeyState>, user: Uuid) -> Option<Decision> {
    match state? {
        KeyState::InFlight(flight) if flight.user == user => Some(Decision::Join(flight.clone())),
        KeyState::Stored { ask_id, settled, user: owner } if *owner == user => {
            settled.then(|| Decision::Replay(Flight::new(*ask_id, user)))
        }
        _ => Some(Decision::Refuse(error(StatusCode::CONFLICT, "this Idempotency-Key belongs to another ask"))),
    }
}

/**
 * Chooses what to do with a request: join, replay, run or refuse.
 *
 * No database round trip before the model call: this relay is the only writer of asks (a lock
 * enforces it) and it loaded every key at startup, so its memory is the authority. The one exception is a session
 * it does not know.
 *
 * `create_ask` calls it when the token and the form are good, and acts on the decision that comes back. Many requests
 * are decided at the same time, on several threads. The keys therefore have a lock that only one request can hold, from
 * the last look until the new flight is in its place. Without it two requests with one key could both start a model
 * call, and both would be paid for. The sessions have another kind of lock, which many requests can read at once. The
 * Python relay comes to the same decisions with `running` and, for a request that joins nothing, with one query to the
 * database (`precheck`).
 *
 * Args:
 * - `app` (`&Shared`): the keys and the sessions in memory.
 * - `key` (`Uuid`): the Idempotency-Key.
 * - `user` (`&User`): who asks.
 * - `session` (`Uuid`): the session named in the path.
 * - `db_calls` (`&mut u32`): counts the lookups the ask had to wait for.
 *
 * Returns:
 * `Decision`: with `Run`, the key is already in flight: the next request with it joins.
 */
async fn decide(app: &Shared, key: Uuid, user: &User, session: Uuid, db_calls: &mut u32) -> Decision {
    if let Some(decision) = settled(app.keys.lock().unwrap().get(&key), user.id) {
        return decision;
    }
    let known = app.sessions.read().unwrap().get(&session).cloned();
    let info = match known {
        Some(info) => Some(info),
        None => {
            *db_calls += 1; // a session this relay has not seen yet costs one lookup, once
            match store::session_info(&app.pool, session).await {
                Ok(Some((user, subject, ended))) => {
                    let info = SessionInfo { user, subject, ended };
                    app.sessions.write().unwrap().insert(session, info.clone());
                    Some(info)
                }
                Ok(None) => None,
                Err(_) => {
                    return Decision::Refuse(error(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "the relay could not start this ask",
                    ))
                }
            }
        }
    };
    let Some(info) = info.filter(|info| info.user == user.id) else {
        return Decision::Refuse(error(StatusCode::NOT_FOUND, "unknown session"));
    };
    if info.ended {
        return Decision::Refuse(error(StatusCode::CONFLICT, "this session has ended"));
    }
    let mut keys = app.keys.lock().unwrap(); // decided and inserted under one lock: one flight per key
    let state = keys.get(&key);
    if let Some(decision) = settled(state, user.id) {
        return decision;
    }
    let ask_id = match state {
        Some(KeyState::Stored { ask_id, .. }) => *ask_id, // the row of the run before is used again
        _ => Uuid::new_v4(),
    };
    let flight = Flight::new(ask_id, user.id);
    keys.insert(key, KeyState::InFlight(flight.clone()));
    Decision::Run { flight, subject: info.subject }
}

/**
 * POST /v1/sessions/{id}/asks: checks the request, then answers with the events of its ask.
 *
 * Every step ends a lap of the stopwatch, up to the hand-over to `run_ask`.
 *
 * Every photo that the app sends to this relay arrives here, through `RelayClient.ask`. Before the first line runs,
 * `stamp` has noted the time and the upload is complete. The steps always come in the same order: `current_user`,
 * `parse_multipart`, `Form.check`, `decide`. A new ask then gets `run_ask` and a settled one `replay`, each as a task,
 * a piece of work that runs beside this request. `sse` goes back to the phone without waiting for either. That is why
 * an ask goes on when the phone hangs up, and why a retry of a running ask only has to read along. With
 * `ASKS_VIA=python` this route does not exist, and `create_ask` of the Python relay answers.
 *
 * Args:
 * - `app` (`State<Shared>`): the state of the relay.
 * - `session` (`Path<String>`): the session id, read here so that a bad one gets our own 422.
 * - `arrival` (`Extension<Arrival>`): when the headers came in. `pre_model_us` counts from there.
 * - `headers` (`HeaderMap`): the token, the Idempotency-Key, the form's boundary, the milliseconds the phone took to
 *   prepare.
 * - `body` (`Bytes`): the upload, read whole before this function starts.
 *
 * Returns:
 * `Response`: 200 with the event stream; or 401, 404, 409, 413, 415, 422, 500 before any event. After that a failure
 * is told by `done`, also for a stored result that cannot be read.
 */
pub(crate) async fn create_ask(
    State(app): State<Shared>,
    Path(session): Path<String>,
    Extension(arrival): Extension<Arrival>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let t0 = Instant::now();
    let mut watch = Stopwatch::since(arrival.0);
    watch.lap("body"); // the upload: it is read before this handler starts
    let mut db_calls = 0u32; // database round trips this ask waits for before the model call
    let Ok(user) = current_user(&app, &headers, &mut db_calls).await else { return Denied.into_response() };
    watch.lap("auth");
    let invalid = |detail: &str| error(StatusCode::UNPROCESSABLE_ENTITY, detail);
    let Ok(session) = Uuid::parse_str(&session) else { return invalid("the session id must be a UUID") };
    let text = |name: &str| headers.get(name).and_then(|value| value.to_str().ok());
    let Some(key) = text("idempotency-key").and_then(|value| Uuid::parse_str(value.trim()).ok()) else {
        return invalid("Idempotency-Key must be a UUID");
    };
    let prep_ms = text("x-client-prep-ms").and_then(|value| value.trim().parse::<i32>().ok());
    let Some(form) = parse_multipart(text("content-type").unwrap_or(""), &body) else {
        return invalid("multipart/form-data expected");
    };
    let deadline = match form.check(&app.cfg) {
        Ok(deadline) => deadline,
        Err((status, detail)) => return error(status, &detail),
    };
    watch.lap("form");

    let decision = decide(&app, key, &user, session, &mut db_calls).await;
    watch.lap("decide");
    match decision {
        Decision::Refuse(response) => response,
        Decision::Join(flight) => sse(flight),
        Decision::Replay(flight) => {
            tokio::spawn(replay(app, flight.clone(), key, session, form.images));
            sse(flight)
        }
        Decision::Run { flight, subject } => {
            let ask = Ask {
                key,
                user,
                session,
                subject,
                images: form.images,
                deadline,
                note: form.note,
                prep_ms,
                t0,
                watch,
                ask_id: flight.ask_id,
                db_calls,
            };
            tokio::spawn(run_ask(app, flight.clone(), ask));
            sse(flight)
        }
    }
}
