//! Storage: every SQL statement of the Rust relay lives here.
//! Same tables and same statements as relay/app/store.py; Python still owns the migrations.

use serde_json::Value;
use sqlx::{postgres::PgPoolOptions, Connection, PgConnection, PgPool, Row};
use uuid::Uuid;

/// One relay writes asks to a database. A session-level advisory lock, held on its own connection
/// for the relay's whole life, makes that an enforced fact: it is what lets the relay answer the
/// idempotency check from memory. Postgres releases the lock the moment that connection dies.
const WRITER_LOCK: i64 = 0x4153_4b52_454c_4159; // "ASKRELAY"

/// None: another relay already holds the lock.
pub async fn take_writer_lock(url: &str) -> sqlx::Result<Option<PgConnection>> {
    let mut conn = PgConnection::connect(url).await?;
    let held: bool = sqlx::query("select pg_try_advisory_lock($1) as held").bind(WRITER_LOCK).fetch_one(&mut conn).await?.get("held");
    Ok(held.then_some(conn))
}

pub async fn lock_is_alive(conn: &mut PgConnection) -> bool {
    sqlx::query("select 1").execute(conn).await.is_ok()
}

/// Every stored ask: (Idempotency-Key, ask id, still pending, owner). Read once, at startup.
pub async fn load_keys(pool: &PgPool) -> sqlx::Result<Vec<(Uuid, Uuid, bool, Uuid)>> {
    let rows = sqlx::query(
        "select a.client_id, a.id, a.status = 'pending' as pending, s.user_id \
         from asks a join sessions s on s.id = a.session_id",
    )
    .fetch_all(pool)
    .await?;
    Ok(rows.iter().map(|r| (r.get("client_id"), r.get("id"), r.get("pending"), r.get("user_id"))).collect())
}

/// Every session: (id, owner, subject, ended). Read once, at startup.
pub async fn load_sessions(pool: &PgPool) -> sqlx::Result<Vec<(Uuid, Uuid, Option<String>, bool)>> {
    let rows = sqlx::query("select id, user_id, subject, ended_at is not null as ended from sessions").fetch_all(pool).await?;
    Ok(rows.iter().map(|r| (r.get("id"), r.get("user_id"), r.get("subject"), r.get("ended"))).collect())
}

pub async fn connect(url: &str) -> sqlx::Result<PgPool> {
    PgPoolOptions::new()
        .max_connections(10)
        .min_connections(1)
        .test_before_acquire(false) // a ping before each query would be a second round trip
        .after_connect(|conn, _| Box::pin(async move { sqlx::query("set statement_timeout = 5000").execute(conn).await.map(|_| ()) }))
        .connect(url)
        .await
}

/// The Python relay applies migrations at its startup. This relay only checks they are there.
pub async fn migration_applied(pool: &PgPool, filename: &str) -> bool {
    sqlx::query("select 1 from schema_migrations where filename = $1").bind(filename).fetch_optional(pool).await.ok().flatten().is_some()
}

// --------------------------------------------------------------------------------- users

/// (name, token_version, revoked)
pub async fn user(pool: &PgPool, id: Uuid) -> sqlx::Result<Option<(String, i32, bool)>> {
    let row = sqlx::query("select name, token_version, revoked_at is not null as revoked from users where id = $1").bind(id).fetch_optional(pool).await?;
    Ok(row.map(|r| (r.get("name"), r.get("token_version"), r.get("revoked"))))
}

// ------------------------------------------------------------------------------ sessions

pub async fn create_session(pool: &PgPool, user: Uuid, device_label: &str, subject: Option<&str>, locale: Option<&str>, meta: &Value) -> sqlx::Result<Uuid> {
    let row = sqlx::query("insert into sessions (user_id, device_label, subject, locale, meta) values ($1, $2, $3, $4, $5) returning id")
        .bind(user)
        .bind(device_label)
        .bind(subject)
        .bind(locale)
        .bind(meta)
        .fetch_one(pool)
        .await?;
    Ok(row.get("id"))
}

pub async fn session(pool: &PgPool, id: Uuid, user: Uuid) -> sqlx::Result<Option<Value>> {
    let row = sqlx::query(
        "select row_to_json(t) as j from (select id, device_label, subject, locale, started_at, ended_at \
         from sessions where id = $1 and user_id = $2) t",
    )
    .bind(id)
    .bind(user)
    .fetch_optional(pool)
    .await?;
    Ok(row.map(|r| r.get("j")))
}

/// (owner, subject, ended) of a session, whoever asks.
pub async fn session_info(pool: &PgPool, id: Uuid) -> sqlx::Result<Option<(Uuid, Option<String>, bool)>> {
    let row = sqlx::query("select user_id, subject, ended_at is not null as ended from sessions where id = $1").bind(id).fetch_optional(pool).await?;
    Ok(row.map(|r| (r.get("user_id"), r.get("subject"), r.get("ended"))))
}

pub async fn end_session(pool: &PgPool, id: Uuid, user: Uuid) -> sqlx::Result<Option<Value>> {
    sqlx::query("update sessions set ended_at = coalesce(ended_at, now()) where id = $1 and user_id = $2").bind(id).bind(user).execute(pool).await?;
    let row = sqlx::query(
        "select row_to_json(t) as j from (select asks, questions, inside_deadline, p50_ttfa_ms, p50_overhead_ms, cost_usd \
         from session_summary where id = $1 and user_id = $2) t",
    )
    .bind(id)
    .bind(user)
    .fetch_optional(pool)
    .await?;
    Ok(row.map(|r| r.get("j")))
}

// ---------------------------------------------------------------------------------- asks

pub struct Pending<'a> {
    pub ask_id: Uuid,
    pub session: Uuid,
    pub key: Uuid,
    pub deadline_s: f64,
    pub note: Option<&'a str>,
    pub client_prep_ms: Option<i32>,
    pub overhead_ms: i32,
    pub pre_model_us: i32,
    pub model: &'a str,
}

/// The pending row. A retry after a crash reuses the row of the same key, and keeps its id.
pub async fn insert_ask(pool: &PgPool, p: &Pending<'_>) -> sqlx::Result<()> {
    sqlx::query(
        "insert into asks (id, session_id, client_id, deadline_s, note, client_prep_ms, overhead_ms, model, pre_model_us) \
         values ($1, $2, $3, $4::float8, $5, $6, $7, $8, $9) \
         on conflict (client_id) do update set overhead_ms = excluded.overhead_ms, model = excluded.model, \
           pre_model_us = excluded.pre_model_us, created_at = now()",
    )
    .bind(p.ask_id)
    .bind(p.session)
    .bind(p.key)
    .bind(p.deadline_s)
    .bind(p.note)
    .bind(p.client_prep_ms)
    .bind(p.overhead_ms)
    .bind(p.model)
    .bind(p.pre_model_us)
    .execute(pool)
    .await
    .map(|_| ())
}

pub struct Call<'a> {
    pub provider: &'a str,
    pub model: &'a str,
    pub effort: Option<&'a str>,
    pub status: &'a str, // ok | refused | error | timeout
    pub ttfa_ms: Option<i32>,
    pub latency_ms: i32,
    pub input_tokens: Option<i32>,
    pub output_tokens: Option<i32>,
    pub cost_usd: Option<f64>,
    pub error: Option<&'a str>,
}

pub struct Finished<'a> {
    pub key: Uuid,
    pub session: Uuid,
    pub user: Uuid,
    pub status: &'a str,
    pub issues: &'a [String],
    pub ttfa_ms: Option<i32>,
    pub total_ms: i32,
    pub model: &'a str,
    pub images: &'a Value,
    pub questions: &'a [Value],
    pub call: Call<'a>,
}

/// One transaction: the llm_calls row (always), the questions, the photos and the ask's final state.
pub async fn finish_ask(pool: &PgPool, f: &Finished<'_>) -> sqlx::Result<()> {
    let mut txn = pool.begin().await?;
    let row = sqlx::query(
        "update asks set status = $1, issues = $2, ttfa_ms = $3, total_ms = $4, model = $5, images = $6, answered_at = now() \
         where client_id = $7 returning id",
    )
    .bind(f.status)
    .bind(serde_json::json!(f.issues))
    .bind(f.ttfa_ms)
    .bind(f.total_ms)
    .bind(f.model)
    .bind(f.images)
    .bind(f.key)
    .fetch_one(&mut *txn)
    .await?;
    let ask_id: Uuid = row.get("id");
    sqlx::query("delete from questions where ask_id = $1").bind(ask_id).execute(&mut *txn).await?; // a re-run replaces them
    sqlx::query(
        "insert into llm_calls (ask_id, provider, model, effort, status, ttfa_ms, latency_ms, input_tokens, output_tokens, cost_usd, error) \
         values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::float8, $11)",
    )
    .bind(ask_id)
    .bind(f.call.provider)
    .bind(f.call.model)
    .bind(f.call.effort)
    .bind(f.call.status)
    .bind(f.call.ttfa_ms)
    .bind(f.call.latency_ms)
    .bind(f.call.input_tokens)
    .bind(f.call.output_tokens)
    .bind(f.call.cost_usd)
    .bind(f.call.error)
    .execute(&mut *txn)
    .await?;
    for q in f.questions {
        sqlx::query(
            "insert into questions (id, ask_id, session_id, user_id, idx, kind, lang, question_text, choices, answer, \
             answer_text, accepted, explanation, confidence) \
             values ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14::float8)",
        )
        .bind(Uuid::parse_str(q["id"].as_str().unwrap_or_default()).unwrap_or_else(|_| Uuid::new_v4()))
        .bind(ask_id)
        .bind(f.session)
        .bind(f.user)
        .bind(q["index"].as_i64().unwrap_or(0) as i32)
        .bind(q["kind"].as_str().unwrap_or("blank"))
        .bind(q["lang"].as_str().unwrap_or("other"))
        .bind(q["question_text"].as_str().unwrap_or(""))
        .bind(&q["choices"])
        .bind(q["answer"].as_str().unwrap_or(""))
        .bind(q["answer_text"].as_str().unwrap_or(""))
        .bind(&q["accepted"])
        .bind(q["explanation"].as_str().unwrap_or(""))
        .bind(q["confidence"].as_f64().unwrap_or(0.5))
        .execute(&mut *txn)
        .await?;
    }
    txn.commit().await
}

const ASK_RESULTS: &str = "select coalesce(json_agg(t order by t.created_at), '[]'::json) as j from ( \
    select a.id as ask_id, a.status, a.deadline_s, a.ttfa_ms, a.total_ms, a.overhead_ms, a.model, a.issues, a.created_at, \
      coalesce((select json_agg(json_build_object('id', q.id, 'index', q.idx, 'kind', q.kind, 'lang', q.lang, \
        'question_text', q.question_text, 'choices', q.choices, 'answer', q.answer, 'answer_text', q.answer_text, \
        'accepted', q.accepted, 'explanation', q.explanation, 'confidence', q.confidence) order by q.idx) \
        from questions q where q.ask_id = a.id), '[]'::json) as questions \
    from asks a where ";

/// Stored asks of a session with their questions, oldest first (the AskResult shape of the API).
pub async fn ask_results(pool: &PgPool, session: Uuid) -> sqlx::Result<Value> {
    let row = sqlx::query(&format!("{ASK_RESULTS} a.session_id = $1) t")).bind(session).fetch_one(pool).await?;
    Ok(row.get("j"))
}

/// One stored ask, for a replay.
pub async fn ask_result(pool: &PgPool, ask_id: Uuid) -> sqlx::Result<Option<Value>> {
    let row = sqlx::query(&format!("{ASK_RESULTS} a.id = $1) t")).bind(ask_id).fetch_one(pool).await?;
    let all: Value = row.get("j");
    Ok(all.as_array().and_then(|asks| asks.first().cloned()))
}
