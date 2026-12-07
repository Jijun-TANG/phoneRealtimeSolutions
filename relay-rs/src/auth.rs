//! Signed per-user tokens. Fails closed: anything unexpected is a 401.

use std::{
    collections::HashMap,
    sync::RwLock,
    time::{Duration, Instant},
};

use axum::{
    http::{header, HeaderMap, StatusCode},
    response::Response,
};
use sqlx::PgPool;
use subtle::ConstantTimeEq;
use uuid::Uuid;

use crate::{error, store, App};

const USER_CACHE: Duration = Duration::from_secs(30);

#[derive(Clone)]
pub struct User {
    pub id: Uuid,
    pub name: String,
}

type Row = Option<(String, i32, bool)>; // name, token_version, revoked

#[derive(Default)]
pub struct Users {
    cache: RwLock<HashMap<Uuid, (Instant, Row)>>,
}

impl Users {
    /// The user row, at most 30 seconds old. `db_calls` counts the lookups an ask had to wait for.
    async fn row(&self, pool: &PgPool, id: Uuid, db_calls: &mut u32) -> Row {
        let cached = {
            let cache = self.cache.read().unwrap();
            cache.get(&id).filter(|(at, _)| at.elapsed() < USER_CACHE).map(|(_, row)| row.clone())
        };
        if let Some(row) = cached {
            return row;
        }
        *db_calls += 1;
        self.refresh(pool, id).await
    }

    /// Read the row again now. A database error counts as "no such user".
    pub async fn refresh(&self, pool: &PgPool, id: Uuid) -> Row {
        let row = store::user(pool, id).await.ok().flatten();
        self.cache.write().unwrap().insert(id, (Instant::now(), row.clone()));
        row
    }
}

pub async fn current_user(app: &App, headers: &HeaderMap, db_calls: &mut u32) -> Result<User, Response> {
    let denied = || error(StatusCode::UNAUTHORIZED, "missing or invalid token");
    let value = headers.get(header::AUTHORIZATION).and_then(|v| v.to_str().ok()).unwrap_or("");
    if value.len() < 7 || !value[..7].eq_ignore_ascii_case("bearer ") {
        return Err(denied());
    }
    let token = value[7..].trim();
    let (uid_hex, signature) = token.split_once('.').unwrap_or((token, ""));
    let id = Uuid::parse_str(uid_hex).map_err(|_| denied())?;
    let Some((name, version, revoked)) = app.users.row(&app.pool, id, db_calls).await else { return Err(denied()) };
    if revoked {
        return Err(denied());
    }
    let expected = app.cfg.signature(id, version);
    if !bool::from(expected.as_bytes().ct_eq(signature.as_bytes())) {
        return Err(denied());
    }
    Ok(User { id, name })
}
