//! AskRelay, the Rust relay: the front door. It answers the ask path itself, with the same
//! contract as relay/app/main.py, and passes everything else to the Python relay behind it.
//! See docs/BUILD_PLAN_RUST.md for why this path is in Rust and docs/BUILD_PLAN.md §6 for the contract.

mod ask;
mod auth;
mod config;
mod llm;
mod s3;
mod store;
mod timing;

use std::{
    collections::HashMap,
    sync::{Arc, Mutex, RwLock},
    time::{Duration, Instant},
};

use axum::{
    body::{Body, Bytes},
    extract::{DefaultBodyLimit, Path, Request, State},
    http::{HeaderMap, HeaderName, Method, StatusCode, Uri},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde_json::{json, Value};
use uuid::Uuid;

pub struct App {
    pub cfg: config::Config,
    pub pool: sqlx::PgPool,
    pub users: auth::Users,
    pub keys: Mutex<HashMap<Uuid, KeyState>>,
    pub sessions: RwLock<HashMap<Uuid, SessionInfo>>,
    pub http: reqwest::Client,
}

pub type Shared = Arc<App>;

/// What this relay knows about an Idempotency-Key.
#[derive(Clone)]
pub enum KeyState {
    InFlight(Arc<ask::Flight>),
    Stored { ask_id: Uuid, pending: bool, user: Uuid },
}

#[derive(Clone)]
pub struct SessionInfo {
    pub user: Uuid,
    pub subject: Option<String>,
    pub ended: bool,
}

/// The moment a request's headers arrived, before its body was read.
#[derive(Clone, Copy)]
pub struct Arrival(pub Instant);

pub fn error(status: StatusCode, detail: &str) -> Response {
    (status, Json(json!({"detail": detail}))).into_response()
}

async fn stamp(mut request: Request, next: Next) -> Response {
    request.extensions_mut().insert(Arrival(Instant::now()));
    next.run(request).await
}

fn not_a_uuid() -> Response {
    error(StatusCode::UNPROCESSABLE_ENTITY, "the session id must be a UUID")
}

async fn healthz(State(app): State<Shared>) -> Json<Value> {
    Json(json!({"ok": true, "name": app.cfg.relay_name, "kind": "mac"}))
}

async fn warm(State(app): State<Shared>, headers: HeaderMap) -> Response {
    match auth::current_user(&app, &headers, &mut 0).await {
        Ok(user) => {
            // Read the user row now, so the next ask finds it fresh and waits for no lookup.
            app.users.refresh(&app.pool, user.id).await;
            tokio::spawn(llm::warm(app.clone())); // and keep the provider connection open
            StatusCode::NO_CONTENT.into_response()
        }
        Err(denied) => denied,
    }
}

async fn create_session(State(app): State<Shared>, headers: HeaderMap, body: Bytes) -> Response {
    let user = match auth::current_user(&app, &headers, &mut 0).await {
        Ok(user) => user,
        Err(denied) => return denied,
    };
    let invalid = |detail: &str| error(StatusCode::UNPROCESSABLE_ENTITY, detail);
    let Ok(body) = serde_json::from_slice::<Value>(&body) else { return invalid("a JSON object is expected") };
    let shorter_than = |value: &Value, max: usize| match value {
        Value::Null => Ok(None),
        Value::String(text) if text.chars().count() <= max => Ok(Some(text.clone())),
        _ => Err(()),
    };
    let Ok(Some(device_label)) = shorter_than(&body["device_label"], 100).map(|label| label.filter(|l| !l.is_empty())) else {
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
    let id = match store::create_session(&app.pool, user.id, &device_label, subject.as_deref(), locale.as_deref(), &meta).await {
        Ok(id) => id,
        Err(_) => return error(StatusCode::INTERNAL_SERVER_ERROR, "the session could not be stored"),
    };
    app.sessions.write().unwrap().insert(id, SessionInfo { user: user.id, subject, ended: false });
    tokio::spawn(llm::warm(app.clone()));
    let profiles: serde_json::Map<String, Value> = app.cfg.profiles.iter().map(|(tier, profile)| (tier.to_string(), json!(profile.to_string()))).collect();
    let body = json!({
        "session_id": id.to_string(),
        "provider": app.cfg.provider,
        "deadlines": config::DEADLINES,
        "default_deadline_s": app.cfg.default_deadline,
        "profiles": profiles,
    });
    (StatusCode::CREATED, Json(body)).into_response()
}

async fn get_session(State(app): State<Shared>, Path(id): Path<String>, headers: HeaderMap) -> Response {
    let user = match auth::current_user(&app, &headers, &mut 0).await {
        Ok(user) => user,
        Err(denied) => return denied,
    };
    let Ok(id) = Uuid::parse_str(&id) else { return not_a_uuid() };
    match (store::session(&app.pool, id, user.id).await, store::ask_results(&app.pool, id).await) {
        (Ok(Some(session)), Ok(asks)) => Json(json!({"session": session, "asks": asks})).into_response(),
        (Ok(None), _) => error(StatusCode::NOT_FOUND, "unknown session"),
        _ => error(StatusCode::INTERNAL_SERVER_ERROR, "the session could not be read"),
    }
}

async fn end_session(State(app): State<Shared>, Path(id): Path<String>, headers: HeaderMap) -> Response {
    let user = match auth::current_user(&app, &headers, &mut 0).await {
        Ok(user) => user,
        Err(denied) => return denied,
    };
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

/// Headers that belong to one connection, not to the message: a proxy never forwards them.
fn hop_by_hop(name: &HeaderName) -> bool {
    matches!(name.as_str(), "connection" | "keep-alive" | "proxy-authenticate" | "proxy-authorization" | "te" | "trailer" | "transfer-encoding" | "upgrade")
}

/// What this relay does not answer itself goes to the Python relay, unchanged, and the reply
/// comes back as a stream: a proxied ask is a Server-Sent Events stream like any other.
async fn proxy(State(app): State<Shared>, method: Method, uri: Uri, headers: HeaderMap, body: Bytes) -> Response {
    let path = uri.path_and_query().map_or("/", |path| path.as_str());
    let mut call = app.http.request(method, format!("{}{path}", app.cfg.python_relay)).body(body);
    for (name, value) in &headers {
        if !hop_by_hop(name) && !matches!(name.as_str(), "host" | "content-length") {
            call = call.header(name, value);
        }
    }
    let Ok(upstream) = call.send().await else {
        return error(StatusCode::BAD_GATEWAY, &format!("the Python relay does not answer at {}", app.cfg.python_relay));
    };
    let mut response = Response::builder().status(upstream.status());
    for (name, value) in upstream.headers() {
        if !hop_by_hop(name) {
            response = response.header(name, value);
        }
    }
    response.body(Body::from_stream(upstream.bytes_stream())).unwrap_or_else(|_| error(StatusCode::BAD_GATEWAY, "the Python relay sent a reply that cannot be passed on"))
}

fn stop(problem: &str) -> ! {
    eprintln!("relay-rs cannot start: {problem}");
    std::process::exit(1)
}

#[tokio::main]
async fn main() {
    let cfg = config::Config::load();
    if let Err(problem) = cfg.check() {
        stop(&problem);
    }
    let pool = match store::connect(&cfg.database_url).await {
        Ok(pool) => pool,
        Err(_) => stop("Postgres cannot be reached at DATABASE_URL (docker compose up -d)"),
    };
    if !store::migration_applied(&pool, "002_pre_model.sql").await {
        stop("migration 002_pre_model.sql is not applied. Start the Python relay once: it applies migrations.");
    }
    // One writer, then everything it must know: only in that order is memory the authority.
    let mut lock = match store::take_writer_lock(&cfg.database_url).await {
        Ok(Some(lock)) => lock,
        Ok(None) => stop("another relay is already writing asks to this database. One relay per database: stop the other one first."),
        Err(_) => stop("Postgres cannot be reached at DATABASE_URL (docker compose up -d)"),
    };
    let loading = Instant::now();
    let (keys, sessions) = match (store::load_keys(&pool).await, store::load_sessions(&pool).await) {
        (Ok(keys), Ok(sessions)) => (keys, sessions),
        _ => stop("the stored asks and sessions could not be loaded"),
    };
    eprintln!("relay-rs: single-writer lock held, {} asks and {} sessions loaded in {} ms", keys.len(), sessions.len(), loading.elapsed().as_millis());
    tokio::spawn(async move {
        // ponytail: if the lock connection drops, exit and let the supervisor restart the relay.
        // Taking the lock again and reloading in place is the upgrade if restarts ever hurt.
        loop {
            tokio::time::sleep(Duration::from_secs(2)).await;
            if !store::lock_is_alive(&mut lock).await {
                eprintln!("relay-rs: the single-writer lock connection is gone, so another relay could start. Stopping.");
                std::process::exit(1);
            }
        }
    });

    let address = format!("{}:{}", config::env("HOST").unwrap_or_else(|| "127.0.0.1".into()), cfg.port);
    let body_limit = (cfg.max_images + 1) * cfg.max_image_bytes + (1 << 20);
    // One client for the provider, the photo store and the Python relay. Idle connections are
    // kept 120 s, so an ask rarely pays a TLS handshake (POST /v1/warm refreshes them).
    let http = match reqwest::Client::builder().connect_timeout(Duration::from_secs(5)).pool_idle_timeout(Duration::from_secs(120)).build() {
        Ok(http) => http,
        Err(problem) => stop(&format!("the HTTP client could not be built: {problem}")),
    };
    let app = Arc::new(App {
        cfg,
        pool,
        users: auth::Users::default(),
        keys: Mutex::new(keys.into_iter().map(|(key, ask_id, pending, user)| (key, KeyState::Stored { ask_id, pending, user })).collect()),
        sessions: RwLock::new(sessions.into_iter().map(|(id, user, subject, ended)| (id, SessionInfo { user, subject, ended })).collect()),
        http,
    });
    // The ask path is answered here. With ASKS_VIA=python, or a provider that only has a Python
    // client, nothing is: this relay still holds the writer lock, and is only a proxy.
    // ponytail: the routing is fixed at startup, so a key is either this relay's or Python's for
    // the whole run, and a restart reloads every key. Remember proxied keys in memory if the
    // routing ever changes while the relay runs.
    let mut router = Router::new();
    if app.cfg.native_asks() {
        router = router
            .route("/healthz", get(healthz))
            .route("/v1/warm", post(warm))
            .route("/v1/sessions", post(create_session))
            .route("/v1/sessions/:id", get(get_session))
            .route("/v1/sessions/:id/end", post(end_session))
            .route("/v1/sessions/:id/asks", post(ask::create_ask));
        tokio::spawn(llm::warm(app.clone()));
    }
    let router = router
        .fallback(proxy)
        .method_not_allowed_fallback(proxy) // GET /v1/sessions, the list, is Python's
        .layer(DefaultBodyLimit::max(body_limit))
        .layer(middleware::from_fn(stamp))
        .with_state(app.clone());
    let listener = match tokio::net::TcpListener::bind(&address).await {
        Ok(listener) => listener,
        Err(problem) => stop(&format!("{address}: {problem}")),
    };
    let profiles: Vec<String> = app.cfg.profiles.iter().map(|(tier, profile)| format!("{tier}s={profile}")).collect();
    let asks = match (app.cfg.native_asks(), app.cfg.asks_via.as_str()) {
        (true, _) => "answered here".to_string(),
        (false, "python") => "passed to the Python relay (ASKS_VIA=python)".to_string(),
        (false, _) => format!("passed to the Python relay (no Rust client for {})", app.cfg.provider),
    };
    eprintln!(
        "relay-rs {:?} ready on {address}: provider={} profiles=[{}] asks={asks} python_relay={}",
        app.cfg.relay_name, app.cfg.provider, profiles.join(", "), app.cfg.python_relay
    );
    if let Err(problem) = axum::serve(listener, router).await {
        stop(&problem.to_string());
    }
}
