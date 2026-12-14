//! The small routes this relay answers itself: health, warm-up and sessions. The ask has its own folder.

use axum::{
    body::Bytes,
    extract::{Path, State},
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde_json::{json, Value};
use uuid::Uuid;

use crate::{
    app::{error, SessionInfo, Shared},
    auth::{current_user, Denied},
    config, llm, store,
};

/**
 * The refusal of a session id that cannot be read.
 *
 * Returns:
 * `Response`: 422.
 */
fn not_a_uuid() -> Response {
    error(StatusCode::UNPROCESSABLE_ENTITY, "the session id must be a UUID")
}

/**
 * GET /healthz: the relay is up, and this is its name. No token needed.
 *
 * Args:
 * - `app` (`State<Shared>`): for the name.
 *
 * Returns:
 * `Json<Value>`: `ok`, `name` and `kind`, which is `mac` for both Mac relays.
 */
pub(crate) async fn healthz(State(app): State<Shared>) -> Json<Value> {
    Json(json!({"ok": true, "name": app.cfg.relay_name, "kind": "mac"}))
}

/**
 * POST /v1/warm: gets ready for an ask that may come soon. The app calls it every 25 s while answer mode is on screen.
 *
 * Args:
 * - `app` (`State<Shared>`): the user rows and the provider connection to refresh.
 * - `headers` (`HeaderMap`): the token.
 *
 * Returns:
 * `Response`: 204 without waiting for the provider, or 401.
 */
pub(crate) async fn warm(State(app): State<Shared>, headers: HeaderMap) -> Response {
    let Ok(user) = current_user(&app, &headers, &mut 0).await else { return Denied.into_response() };
    // Read the user row now, so the next ask finds it fresh and waits for no lookup.
    app.users.refresh(&app.pool, user.id).await;
    tokio::spawn(llm::warm(app.clone())); // and keep the provider connection open
    StatusCode::NO_CONTENT.into_response()
}

/**
 * POST /v1/sessions: opens a session and keeps it in memory, so that its first ask looks nothing up.
 *
 * The same limits as `SessionIn` in relay-py/app/routes/sessions.py, checked by hand.
 *
 * Args:
 * - `app` (`State<Shared>`): the database, the sessions in memory, the settings to report.
 * - `headers` (`HeaderMap`): the token.
 * - `body` (`Bytes`): JSON with `device_label`, and optionally `subject`, `locale` and `meta`.
 *
 * Returns:
 * `Response`: 201 with the id, the provider, the deadlines, the default one and the profile of each; or 401, 422, 500.
 */
pub(crate) async fn create_session(State(app): State<Shared>, headers: HeaderMap, body: Bytes) -> Response {
    let Ok(user) = current_user(&app, &headers, &mut 0).await else { return Denied.into_response() };
    let invalid = |detail: &str| error(StatusCode::UNPROCESSABLE_ENTITY, detail);
    let Ok(body) = serde_json::from_slice::<Value>(&body) else { return invalid("a JSON object is expected") };
    let shorter_than = |value: &Value, max: usize| match value {
        Value::Null => Ok(None),
        Value::String(text) if text.chars().count() <= max => Ok(Some(text.clone())),
        _ => Err(()),
    };
    let Ok(Some(device_label)) = shorter_than(&body["device_label"], 100).map(|label| label.filter(|l| !l.is_empty()))
    else {
        return invalid("device_label: 1 to 100 characters");
    };
    let (Ok(subject), Ok(locale)) = (shorter_than(&body["subject"], 200), shorter_than(&body["locale"], 20)) else {
        return invalid("subject: at most 200 characters, locale: at most 20");
    };
    let meta = match &body["meta"] {
        Value::Null => json!({}),
        meta @ Value::Object(_) => meta.clone(),
        _ => return invalid("meta must be an object"),
    };
    let id =
        match store::create_session(&app.pool, user.id, &device_label, subject.as_deref(), locale.as_deref(), &meta)
            .await
        {
            Ok(id) => id,
            Err(_) => return error(StatusCode::INTERNAL_SERVER_ERROR, "the session could not be stored"),
        };
    app.sessions.write().unwrap().insert(id, SessionInfo { user: user.id, subject, ended: false });
    tokio::spawn(llm::warm(app.clone()));
    let profiles: serde_json::Map<String, Value> =
        app.cfg.profiles.iter().map(|(tier, profile)| (tier.to_string(), json!(profile.to_string()))).collect();
    let body = json!({
        "session_id": id.to_string(),
        "provider": app.cfg.provider,
        "deadlines": config::DEADLINES,
        "default_deadline_s": app.cfg.default_deadline,
        "profiles": profiles,
    });
    (StatusCode::CREATED, Json(body)).into_response()
}

/**
 * GET /v1/sessions/{id}: one session with its asks and their questions, for its owner only.
 *
 * Args:
 * - `app` (`State<Shared>`): the database.
 * - `id` (`Path<String>`): the session id, read here so that a bad one gets our own 422.
 * - `headers` (`HeaderMap`): the token.
 *
 * Returns:
 * `Response`: 200 with `session` and `asks`; 404 also for the session of somebody else; or 401, 422, 500.
 */
pub(crate) async fn get_session(State(app): State<Shared>, Path(id): Path<String>, headers: HeaderMap) -> Response {
    let Ok(user) = current_user(&app, &headers, &mut 0).await else { return Denied.into_response() };
    let Ok(id) = Uuid::parse_str(&id) else { return not_a_uuid() };
    match (store::session(&app.pool, id, user.id).await, store::ask_results(&app.pool, id).await) {
        (Ok(Some(session)), Ok(asks)) => Json(json!({"session": session, "asks": asks})).into_response(),
        (Ok(None), _) => error(StatusCode::NOT_FOUND, "unknown session"),
        _ => error(StatusCode::INTERNAL_SERVER_ERROR, "the session could not be read"),
    }
}

/**
 * POST /v1/sessions/{id}/end: closes a session and sums it up. From then on a new ask in it is refused from memory;
 * one that is settled can still be replayed.
 *
 * Args:
 * - `app` (`State<Shared>`): the database, then the copy in memory.
 * - `id` (`Path<String>`): the session id.
 * - `headers` (`HeaderMap`): the token.
 *
 * Returns:
 * `Response`: 200 with the summary, also when the session had ended before; or 401, 404, 422, 500.
 */
pub(crate) async fn end_session(State(app): State<Shared>, Path(id): Path<String>, headers: HeaderMap) -> Response {
    let Ok(user) = current_user(&app, &headers, &mut 0).await else { return Denied.into_response() };
    let Ok(id) = Uuid::parse_str(&id) else { return not_a_uuid() };
    match store::end_session(&app.pool, id, user.id).await {
        Ok(Some(summary)) => {
            if let Some(session) = app.sessions.write().unwrap().get_mut(&id) {
                session.ended = true;
            }
            Json(summary).into_response()
        }
        Ok(None) => error(StatusCode::NOT_FOUND, "unknown session"),
        Err(_) => error(StatusCode::INTERNAL_SERVER_ERROR, "the session could not be ended"),
    }
}
