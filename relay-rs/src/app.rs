//! What every part of the relay shares: its state, the moment a request arrived, the shape of an error.

use std::{
    collections::HashMap,
    sync::{Arc, Mutex, RwLock},
    time::Instant,
};

use axum::{
    extract::Request,
    http::StatusCode,
    middleware::Next,
    response::{IntoResponse, Response},
    Json,
};
use serde_json::json;
use uuid::Uuid;

use crate::{ask::Flight, auth::Users, config::Config};

/** The state of the relay, one for the whole process. */
pub(crate) struct App {
    pub(crate) cfg: Config,
    pub(crate) pool: sqlx::PgPool,
    pub(crate) users: Users,
    pub(crate) keys: Mutex<HashMap<Uuid, KeyState>>,
    pub(crate) sessions: RwLock<HashMap<Uuid, SessionInfo>>,
    pub(crate) http: reqwest::Client,
}

/** The state as the routes and the tasks of the asks hold it. */
pub(crate) type Shared = Arc<App>;

/** What this relay knows about an Idempotency-Key. */
#[derive(Clone)]
pub(crate) enum KeyState {
    InFlight(Arc<Flight>),
    Stored { ask_id: Uuid, settled: bool, user: Uuid }, // not settled: the next request runs the ask again
}

/** What an ask needs to know about its session. */
#[derive(Clone)]
pub(crate) struct SessionInfo {
    pub(crate) user: Uuid,
    pub(crate) subject: Option<String>,
    pub(crate) ended: bool,
}

/** The moment a request's headers arrived, before its body was read. */
#[derive(Clone, Copy)]
pub(crate) struct Arrival(pub(crate) Instant);

/**
 * Notes when a request arrived, for the stopwatch of its ask.
 *
 * The outermost layer: it runs on the headers alone, so the upload that follows is part of `pre_model_us`.
 *
 * Args:
 * - `request` (`Request`): gets its `Arrival` as an extension.
 * - `next` (`Next`): the other layers, then the route.
 *
 * Returns:
 * `Response`: what the route answers, untouched.
 */
pub(crate) async fn stamp(mut request: Request, next: Next) -> Response {
    request.extensions_mut().insert(Arrival(Instant::now()));
    next.run(request).await
}

/**
 * An error in the shape every client of the API reads: `{"detail": "…"}`.
 *
 * Args:
 * - `status` (`StatusCode`): 4xx or 5xx.
 * - `detail` (`&str`): one sentence, without any secret: the app may show it.
 *
 * Returns:
 * `Response`: the status and the JSON.
 */
pub(crate) fn error(status: StatusCode, detail: &str) -> Response {
    (status, Json(json!({"detail": detail}))).into_response()
}
