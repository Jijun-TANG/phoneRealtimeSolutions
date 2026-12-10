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

use crate::{config::Config, error, store, App};

const USER_CACHE: Duration = Duration::from_secs(30);
/// A token the cached row refuses makes this relay read the row again: at most this often per user.
const RECHECK_EVERY: Duration = Duration::from_secs(1);

#[derive(Clone)]
pub struct User {
    pub id: Uuid,
    pub name: String,
}

type Row = Option<(String, i32, bool)>; // name, token_version, revoked

#[derive(Default)]
pub struct Users {
    cache: RwLock<HashMap<Uuid, (Instant, Row)>>,
    rechecked: tokio::sync::Mutex<HashMap<Uuid, Instant>>, // the last forced read of a user's row
}

impl Users {
    /// The user row, at most 30 seconds old, and whether it was read from the database just now.
    /// `db_calls` counts the lookups an ask had to wait for.
    async fn row(&self, pool: &PgPool, id: Uuid, db_calls: &mut u32) -> (Row, bool) {
        let cached = {
            let cache = self.cache.read().unwrap();
            cache.get(&id).filter(|(at, _)| at.elapsed() < USER_CACHE).map(|(_, row)| row.clone())
        };
        if let Some(row) = cached {
            return (row, false);
        }
        *db_calls += 1;
        (self.refresh(pool, id).await, true)
    }

    /// Read the row again now. A database error counts as "no such user".
    pub async fn refresh(&self, pool: &PgPool, id: Uuid) -> Row {
        let row = store::user(pool, id).await.ok().flatten();
        self.cache.write().unwrap().insert(id, (Instant::now(), row.clone()));
        row
    }

    /// The cached copy refused a token: the Python relay may have changed the row since (a new
    /// password, a reset, "sign out everywhere", an account enabled again). Read it once more,
    /// at most once a second per user whatever arrives. Requests that come together share that
    /// one read: they wait on the lock, then see the row the first of them fetched.
    async fn recheck(&self, pool: &PgPool, id: Uuid, db_calls: &mut u32) -> Row {
        let mut rechecked = self.rechecked.lock().await;
        if rechecked.get(&id).is_some_and(|at| at.elapsed() < RECHECK_EVERY) {
            return self.cache.read().unwrap().get(&id).and_then(|(_, row)| row.clone());
        }
        *db_calls += 1;
        let row = self.refresh(pool, id).await;
        rechecked.retain(|_, at| at.elapsed() < RECHECK_EVERY); // only the last second is ever needed
        rechecked.insert(id, Instant::now());
        row
    }
}

/// The user's name when this row accepts this signature.
fn accepted(cfg: &Config, id: Uuid, row: &Row, signature: &str) -> Option<String> {
    let (name, version, revoked) = row.as_ref()?;
    let expected = cfg.signature(id, *version);
    (!revoked && bool::from(expected.as_bytes().ct_eq(signature.as_bytes()))).then(|| name.clone())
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
    let (row, just_read) = app.users.row(&app.pool, id, db_calls).await;
    if let Some(name) = accepted(&app.cfg, id, &row, signature) {
        return Ok(User { id, name });
    }
    if just_read {
        return Err(denied()); // the database itself said no
    }
    let row = app.users.recheck(&app.pool, id, db_calls).await;
    accepted(&app.cfg, id, &row, signature).map(|name| User { id, name }).ok_or_else(denied)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_row_accepts_only_its_own_version_and_never_when_revoked() {
        let cfg = Config { relay_secret: "s".repeat(32), ..Config::load() };
        let id = Uuid::new_v4();
        let row = |version, revoked| Some(("alice".to_string(), version, revoked));
        let signature = cfg.signature(id, 2);
        assert_eq!(accepted(&cfg, id, &row(2, false), &signature).as_deref(), Some("alice"));
        assert_eq!(accepted(&cfg, id, &row(1, false), &signature), None); // a cached copy one version behind
        assert_eq!(accepted(&cfg, id, &row(2, true), &signature), None);
        assert_eq!(accepted(&cfg, id, &None, &signature), None);
        assert_eq!(accepted(&cfg, Uuid::new_v4(), &row(2, false), &signature), None);
    }
}
