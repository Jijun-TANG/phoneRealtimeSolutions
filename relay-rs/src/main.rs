//! AskRelay, the Rust relay: the front door. It answers the ask path itself, with the same
//! contract as relay-py, and passes everything else to the Python relay behind it.
//! See docs/BUILD_PLAN_RUST.md for why this path is in Rust and docs/BUILD_PLAN.md §6 for the contract.
//!
//! This file is the startup, top to bottom. Each step either works or stops the relay with one sentence.

mod app;
mod ask;
mod auth;
mod config;
mod llm;
mod proxy;
mod routes;
mod s3;
mod store;
mod timing;

use std::{
    collections::HashMap,
    sync::{Arc, Mutex, RwLock},
    time::{Duration, Instant},
};

use axum::{
    extract::DefaultBodyLimit,
    middleware,
    routing::{get, post},
    Router,
};
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use crate::{
    app::{App, KeyState, SessionInfo, Shared},
    config::Config,
};

const NO_POSTGRES: &str = "Postgres cannot be reached at DATABASE_URL (docker compose up -d)";

/**
 * Says in one sentence why the relay cannot run, and exits with status 1.
 *
 * Args:
 * - `problem` (`&str`): the sentence, with what to do about it when that is known.
 *
 * Returns:
 * `!`: never.
 */
fn stop(problem: &str) -> ! {
    eprintln!("relay-rs cannot start: {problem}");
    std::process::exit(1)
}

/** Starts the relay: configuration, database, writer lock, memory, routes. Any step that fails ends the process. */
#[tokio::main]
async fn main() {
    let cfg = Config::load();
    if let Err(problem) = cfg.check() {
        stop(&problem);
    }
    let pool = open_database(&cfg).await;
    // One writer, then everything it must know: only in that order is memory the authority.
    let lock = become_only_writer(&cfg).await;
    let (keys, sessions) = load_memory(&pool).await;
    tokio::spawn(watch_writer_lock(lock));

    let address = format!("{}:{}", config::env("HOST").unwrap_or_else(|| "127.0.0.1".into()), cfg.port);
    let app = Arc::new(App {
        http: http_client(),
        cfg,
        pool,
        users: auth::Users::default(),
        keys: Mutex::new(keys),
        sessions: RwLock::new(sessions),
    });
    if app.cfg.native_asks() {
        tokio::spawn(llm::warm(app.clone()));
    }
    let router = router(app.clone());
    let listener =
        tokio::net::TcpListener::bind(&address).await.unwrap_or_else(|problem| stop(&format!("{address}: {problem}")));
    announce(&app.cfg, &address);
    if let Err(problem) = axum::serve(listener, router).await {
        stop(&problem.to_string());
    }
}

/**
 * Connects to Postgres and checks that the Python relay has applied the last migration the ask path needs.
 *
 * Args:
 * - `cfg` (`&Config`): the database address.
 *
 * Returns:
 * `PgPool`: the connections every query goes through, but for the writer lock, which has its own.
 */
async fn open_database(cfg: &Config) -> PgPool {
    let Ok(pool) = store::connect(&cfg.database_url).await else { stop(NO_POSTGRES) };
    if !store::migration_applied(&pool, "002_pre_model.sql").await {
        stop("migration 002_pre_model.sql is not applied. Start the Python relay once: it applies migrations.");
    }
    pool
}

/**
 * Makes this relay the only writer of asks in its database.
 *
 * Args:
 * - `cfg` (`&Config`): the database address.
 *
 * Returns:
 * `PgConnection`: the connection that holds the lock. The lock lasts as long as it does.
 */
async fn become_only_writer(cfg: &Config) -> PgConnection {
    match store::take_writer_lock(&cfg.database_url).await {
        Ok(Some(lock)) => lock,
        Ok(None) => stop(
            "another relay is already writing asks to this database. One relay per database: stop the other one first.",
        ),
        Err(_) => stop(NO_POSTGRES),
    }
}

/**
 * Loads every stored Idempotency-Key and session, so that an ask waits for no query.
 *
 * Args:
 * - `pool` (`&PgPool`): the database, its writer lock already held.
 *
 * Returns:
 * `(HashMap<Uuid, KeyState>, HashMap<Uuid, SessionInfo>)`: the stored asks by key, the sessions by id.
 */
async fn load_memory(pool: &PgPool) -> (HashMap<Uuid, KeyState>, HashMap<Uuid, SessionInfo>) {
    let loading = Instant::now();
    let (Ok(keys), Ok(sessions)) = (store::load_keys(pool).await, store::load_sessions(pool).await) else {
        stop("the stored asks and sessions could not be loaded")
    };
    eprintln!(
        "relay-rs: single-writer lock held, {} asks and {} sessions loaded in {} ms",
        keys.len(),
        sessions.len(),
        loading.elapsed().as_millis()
    );
    (
        keys.into_iter()
            .map(|(key, ask_id, settled, user)| (key, KeyState::Stored { ask_id, settled, user }))
            .collect(),
        sessions.into_iter().map(|(id, user, subject, ended)| (id, SessionInfo { user, subject, ended })).collect(),
    )
}

/**
 * Stops the relay when the connection that holds the writer lock is gone. Looks every 2 s, for the relay's whole life.
 *
 * Args:
 * - `lock` (`PgConnection`): the connection that holds the lock.
 */
async fn watch_writer_lock(mut lock: PgConnection) {
    // ponytail: if the lock connection drops, exit and let the supervisor restart the relay.
    // Taking the lock again and reloading in place is the upgrade if restarts ever hurt.
    loop {
        tokio::time::sleep(Duration::from_secs(2)).await;
        if !store::lock_is_alive(&mut lock).await {
            eprintln!("relay-rs: the single-writer lock connection is gone, so another relay could start. Stopping.");
            std::process::exit(1);
        }
    }
}

/**
 * One client for the provider, the photo store and the Python relay. Idle connections are
 * kept 120 s, so an ask rarely pays a TLS handshake (POST /v1/warm refreshes them).
 *
 * Only the connection has a time limit (5 s): a reply has none, unless the caller sets one.
 *
 * Returns:
 * `reqwest::Client`: the client, shared by every request.
 */
fn http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(5))
        .pool_idle_timeout(Duration::from_secs(120))
        .build()
        .unwrap_or_else(|problem| stop(&format!("the HTTP client could not be built: {problem}")))
}

/**
 * The routes answered here, and the way to the Python relay for everything else.
 *
 * With ASKS_VIA=python, or a provider that only has a Python client, nothing is answered here:
 * this relay still holds the writer lock, and is only a proxy.
 *
 * Args:
 * - `app` (`Shared`): the state every route reads.
 *
 * Returns:
 * `Router`: the routes, the body limit and the stamp of arrival.
 */
fn router(app: Shared) -> Router {
    // ponytail: the routing is fixed at startup, so a key is either this relay's or Python's for
    // the whole run, and a restart reloads every key. Remember proxied keys in memory if the
    // routing ever changes while the relay runs.
    let mut router = Router::new();
    if app.cfg.native_asks() {
        router = router
            .route("/healthz", get(routes::healthz))
            .route("/v1/warm", post(routes::warm))
            .route("/v1/sessions", post(routes::create_session))
            .route("/v1/sessions/:id", get(routes::get_session))
            .route("/v1/sessions/:id/end", post(routes::end_session))
            .route("/v1/sessions/:id/asks", post(ask::create_ask));
    }
    let body_limit = (app.cfg.max_images + 1) * app.cfg.max_image_bytes + (1 << 20);
    router
        .fallback(proxy::proxy)
        .method_not_allowed_fallback(proxy::proxy) // GET /v1/sessions, the list, is Python's
        .layer(DefaultBodyLimit::max(body_limit))
        .layer(middleware::from_fn(app::stamp))
        .with_state(app)
}

/**
 * Says on the log that the relay is ready, with what decides its answers.
 *
 * Args:
 * - `cfg` (`&Config`): the provider, the profiles and the routing.
 * - `address` (`&str`): where the relay listens.
 */
fn announce(cfg: &Config, address: &str) {
    let profiles: Vec<String> = cfg.profiles.iter().map(|(tier, profile)| format!("{tier}s={profile}")).collect();
    let asks = match (cfg.native_asks(), cfg.asks_via.as_str()) {
        (true, _) => "answered here".to_string(),
        (false, "python") => "passed to the Python relay (ASKS_VIA=python)".to_string(),
        (false, _) => format!("passed to the Python relay (no Rust client for {})", cfg.provider),
    };
    eprintln!(
        "relay-rs {:?} ready on {address}: provider={} profiles=[{}] asks={asks} python_relay={}",
        cfg.relay_name,
        cfg.provider,
        profiles.join(", "),
        cfg.python_relay
    );
}
