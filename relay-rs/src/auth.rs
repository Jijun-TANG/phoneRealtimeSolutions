//! Signed per-user tokens. Fails closed: anything unexpected is a 401.

use std::{
    collections::HashMap,
    sync::RwLock,
    time::{Duration, Instant},
};

use axum::{
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use sqlx::PgPool;
use subtle::ConstantTimeEq;
use uuid::Uuid;

use crate::{
    app::{error, App},
    config::Config,
    store,
};

/**
 * How long a user row is trusted without reading it again. An old token, or the token of a disabled user, can
 * still work here for that long: only a refused token or POST /v1/warm has the row read sooner.
 */
const USER_CACHE: Duration = Duration::from_secs(30);
/** A token the cached row refuses makes this relay read the row again: at most this often per user. */
const RECHECK_EVERY: Duration = Duration::from_secs(1);

/** Who sent a request: the owner of its token. `name` is what the log shows. */
#[derive(Clone)]
pub(crate) struct User {
    pub(crate) id: Uuid,
    pub(crate) name: String,
}

/** A request without a valid token. The answer is the same 401 whatever the reason. */
pub(crate) struct Denied;

impl IntoResponse for Denied {
    /**
     * The refusal every route gives.
     *
     * Returns:
     * `Response`: 401, `missing or invalid token`.
     */
    fn into_response(self) -> Response {
        error(StatusCode::UNAUTHORIZED, "missing or invalid token")
    }
}

/** What the database says of a user: (name, token_version, revoked). `None`: there is no such user. */
type Row = Option<(String, i32, bool)>;

/** The user rows read lately. */
#[derive(Default)]
pub(crate) struct Users {
    cache: RwLock<HashMap<Uuid, (Instant, Row)>>,
    rechecked: tokio::sync::Mutex<HashMap<Uuid, Instant>>, // the last forced read of a user's row
}

impl Users {
    /**
     * The user row, from memory when it is less than 30 seconds old.
     *
     * Args:
     * - `pool` (`&PgPool`): read when the copy is missing or too old.
     * - `id` (`Uuid`): the user the token names.
     * - `db_calls` (`&mut u32`): counts the lookups an ask had to wait for.
     *
     * Returns:
     * `(Row, bool)`: the row, and whether it was read from the database just now.
     */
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

    /**
     * Reads the row again now, and keeps what it found. A database error counts as "no such user".
     *
     * Args:
     * - `pool` (`&PgPool`): the database.
     * - `id` (`Uuid`): the user.
     *
     * Returns:
     * `Row`: `None` for a user that does not exist, or on an error. That is kept too, and `recheck` corrects it.
     */
    pub(crate) async fn refresh(&self, pool: &PgPool, id: Uuid) -> Row {
        let row = store::user(pool, id).await.ok().flatten();
        self.cache.write().unwrap().insert(id, (Instant::now(), row.clone()));
        row
    }

    /**
     * Reads the row once more after the cached copy refused a token, at most once a second per user.
     *
     * The Python relay may have changed the row since: a new password, a reset, "sign out everywhere", an
     * account enabled again. The limit holds whatever arrives: a flood of forged tokens for one user costs
     * one read a second. Requests that come together share that read: they wait on the lock, then see the
     * row the first of them fetched.
     *
     * Args:
     * - `pool` (`&PgPool`): the database.
     * - `id` (`Uuid`): the user the token names.
     * - `db_calls` (`&mut u32`): counts the lookups an ask had to wait for.
     *
     * Returns:
     * `Row`: at most a second old.
     */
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

/**
 * Checks a signature against a user row, in constant time. A revoked user is refused whatever the signature.
 *
 * Args:
 * - `cfg` (`&Config`): the secret.
 * - `id` (`Uuid`): the user the token names.
 * - `row` (`&Row`): what the database says of that user.
 * - `signature` (`&str`): the second half of the token.
 *
 * Returns:
 * `Option<String>`: the user's name when the token is good.
 */
fn accepted(cfg: &Config, id: Uuid, row: &Row, signature: &str) -> Option<String> {
    let (name, version, revoked) = row.as_ref()?;
    let expected = cfg.signature(id, *version);
    (!revoked && bool::from(expected.as_bytes().ct_eq(signature.as_bytes()))).then(|| name.clone())
}

/**
 * Finds out who sent a request, from its `Authorization: Bearer` header. Anything unexpected is refused.
 *
 * A refusal that rests on a cached row is checked against the database once more: a token made a moment
 * ago works at once, or a second later when another refused token of that user has just forced a read.
 *
 * Args:
 * - `app` (`&App`): the secret, the user rows, the database.
 * - `headers` (`&HeaderMap`): those of the request.
 * - `db_calls` (`&mut u32`): counts the lookups an ask had to wait for. The other routes pass a throwaway.
 *
 * Returns:
 * `Result<User, Denied>`: the owner of the token. `Denied` never says why.
 */
pub(crate) async fn current_user(app: &App, headers: &HeaderMap, db_calls: &mut u32) -> Result<User, Denied> {
    let value = headers.get(header::AUTHORIZATION).and_then(|v| v.to_str().ok()).unwrap_or("");
    if value.len() < 7 || !value[..7].eq_ignore_ascii_case("bearer ") {
        return Err(Denied);
    }
    let token = value[7..].trim();
    let (uid_hex, signature) = token.split_once('.').unwrap_or((token, ""));
    let id = Uuid::parse_str(uid_hex).map_err(|_| Denied)?;
    let (row, just_read) = app.users.row(&app.pool, id, db_calls).await;
    if let Some(name) = accepted(&app.cfg, id, &row, signature) {
        return Ok(User { id, name });
    }
    if just_read {
        return Err(Denied); // the database itself said no
    }
    let row = app.users.recheck(&app.pool, id, db_calls).await;
    accepted(&app.cfg, id, &row, signature).map(|name| User { id, name }).ok_or(Denied)
}

#[cfg(test)]
mod tests {
    use super::*;

    /** One signature, five cases: only the right user at the right version, not revoked, lets it in. */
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
