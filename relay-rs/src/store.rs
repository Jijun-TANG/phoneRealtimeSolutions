//! Storage: every SQL statement of the Rust relay lives here.
//! The same tables as relay-py/app/store/, and the same rows in them; Python still owns the migrations.

use serde_json::Value;
use sqlx::{postgres::PgPoolOptions, Connection, PgConnection, PgPool, Row};
use uuid::Uuid;

/**
 * One relay writes asks to a database. A session-level advisory lock, held on its own connection
 * for the relay's whole life, makes that an enforced fact: it is what lets the relay answer the
 * idempotency check from memory. Postgres releases the lock the moment that connection dies.
 */
const WRITER_LOCK: i64 = 0x4153_4b52_454c_4159; // "ASKRELAY"

/**
 * Takes the lock of the only writer, on a connection of its own.
 *
 * `become_only_writer` calls it once, before the keys are loaded. Postgres says at once whether the lock is free, and
 * nobody waits in line for it. The connection is not one of the pool, the stock that all queries share, because the
 * pool may close a connection or lend it to others, and the lock would go with it. `watch_writer_lock` holds on to it
 * from then on. When the process ends, however it ends, the connection closes and the next relay can have the lock.
 *
 * Args:
 * - `url` (`&str`): the database address.
 *
 * Returns:
 * `sqlx::Result<Option<PgConnection>>`: the connection that holds the lock, `None` when another relay already has it.
 */
pub(crate) async fn take_writer_lock(url: &str) -> sqlx::Result<Option<PgConnection>> {
    let mut conn = PgConnection::connect(url).await?;
    let held: bool = sqlx::query("select pg_try_advisory_lock($1) as held")
        .bind(WRITER_LOCK)
        .fetch_one(&mut conn)
        .await?
        .get("held");
    Ok(held.then_some(conn))
}

/**
 * Checks that the connection behind the writer lock still answers. Without it, Postgres has released the lock.
 *
 * `watch_writer_lock` calls it every two seconds, for as long as the relay runs. The question reads no table: what
 * counts is that a reply comes at all. No request waits for it, because this connection is used for nothing else. If
 * the answer is no the relay ends itself, since another one could have taken the lock already.
 *
 * Args:
 * - `conn` (`&mut PgConnection`): the one `take_writer_lock` gave.
 *
 * Returns:
 * `bool`: false once it is gone.
 */
pub(crate) async fn lock_is_alive(conn: &mut PgConnection) -> bool {
    sqlx::query("select 1").execute(conn).await.is_ok()
}

/**
 * Reads the key of every stored ask, and what it stands for. Once, at startup.
 *
 * `load_memory` calls it when the writer lock is held, so no other relay adds a key meanwhile. Each row becomes a
 * `KeyState::Stored`, and from then on `decide` recognises a retry without a query. The owner comes from the session,
 * because an ask does not name its user. The Python relay loads nothing at startup: it asks the database each time,
 * with `precheck`.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 *
 * Returns:
 * `sqlx::Result<Vec<(Uuid, Uuid, bool, Uuid)>>`: (Idempotency-Key, ask id, settled, owner) of each. An ask that is
 * pending or failed is not settled: the next request with its key runs it again.
 */
pub(crate) async fn load_keys(pool: &PgPool) -> sqlx::Result<Vec<(Uuid, Uuid, bool, Uuid)>> {
    let rows = sqlx::query(
        "select a.client_id, a.id, a.status in ('answered', 'late', 'refused') as settled, s.user_id \
         from asks a join sessions s on s.id = a.session_id",
    )
    .fetch_all(pool)
    .await?;
    Ok(rows.iter().map(|r| (r.get("client_id"), r.get("id"), r.get("settled"), r.get("user_id"))).collect())
}

/**
 * Reads every session. Once, at startup.
 *
 * It follows `load_keys` in `load_memory`, before the relay serves anybody. `decide` reads from the result whose
 * session it is, what it is about and whether it has ended. Sessions that are opened later are added by the route
 * `create_session`. One that was made elsewhere, for instance by the Python relay, is looked up with `session_info`
 * when its first ask comes.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 *
 * Returns:
 * `sqlx::Result<Vec<(Uuid, Uuid, Option<String>, bool)>>`: (id, owner, subject, ended) of each.
 */
pub(crate) async fn load_sessions(pool: &PgPool) -> sqlx::Result<Vec<(Uuid, Uuid, Option<String>, bool)>> {
    let rows =
        sqlx::query("select id, user_id, subject, ended_at is not null as ended from sessions").fetch_all(pool).await?;
    Ok(rows.iter().map(|r| (r.get("id"), r.get("user_id"), r.get("subject"), r.get("ended"))).collect())
}

/**
 * Opens the pool every query goes through, but for the writer lock: 1 to 10 connections, 5 seconds at most per
 * statement.
 *
 * `open_database` calls it once at startup, and the pool then serves all routes and all asks until the relay ends. Each
 * query borrows a connection and gives it back, and when all of them are out the next query waits. If its user and its
 * session are in memory, an ask borrows its first connection for the pending row, beside the model call and not before
 * it. `burst` does not use this pool, it opens its own.
 *
 * Args:
 * - `url` (`&str`): the database address.
 *
 * Returns:
 * `sqlx::Result<PgPool>`: the pool, with its first connection made.
 */
pub(crate) async fn connect(url: &str) -> sqlx::Result<PgPool> {
    PgPoolOptions::new()
        .max_connections(10)
        .min_connections(1)
        .test_before_acquire(false) // a ping before each query would be a second round trip
        .after_connect(|conn, _| {
            Box::pin(async move { sqlx::query("set statement_timeout = 5000").execute(conn).await.map(|_| ()) })
        })
        .connect(url)
        .await
}

/**
 * Checks that a migration is there. The Python relay applies them at its startup; this relay only looks.
 *
 * Directly after `connect`, `open_database` asks it about the migration that added the column `pre_model_us`, which
 * `insert_ask` fills. The table it reads is kept by the Python relay, in `migrate`. If the answer is no, `stop` ends
 * the start with a sentence that says what to do.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `filename` (`&str`): the name of the file in relay-py/migrations.
 *
 * Returns:
 * `bool`: false also when the question fails, as on a database that has never seen a migration.
 */
pub(crate) async fn migration_applied(pool: &PgPool, filename: &str) -> bool {
    sqlx::query("select 1 from schema_migrations where filename = $1")
        .bind(filename)
        .fetch_optional(pool)
        .await
        .ok()
        .flatten()
        .is_some()
}

// --------------------------------------------------------------------------------- users

/**
 * What a token is checked against.
 *
 * `Users.refresh` calls it and keeps the row in memory, so one query serves the requests of that user for the next 30
 * seconds. The rows are written by the Python relay, where people sign up, change their password or sign out
 * everywhere. Raising `token_version` there is enough to end the old tokens: `accepted` refuses them as soon as the row
 * has been read again.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `id` (`Uuid`): the user the token names.
 *
 * Returns:
 * `sqlx::Result<Option<(String, i32, bool)>>`: (name, token_version, revoked), `None` for an unknown user.
 */
pub(crate) async fn user(pool: &PgPool, id: Uuid) -> sqlx::Result<Option<(String, i32, bool)>> {
    let row = sqlx::query("select name, token_version, revoked_at is not null as revoked from users where id = $1")
        .bind(id)
        .fetch_optional(pool)
        .await?;
    Ok(row.map(|r| (r.get("name"), r.get("token_version"), r.get("revoked"))))
}

// ------------------------------------------------------------------------------ sessions

/**
 * Stores a new session.
 *
 * The route `create_session` calls it after its checks, and puts the new session into memory when the id has come back.
 * The app opens a session before the first photo, so no answer waits for this insert. After a restart `load_sessions`
 * finds the row again. The history lists the session once something has been asked in it.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `user` (`Uuid`): its owner.
 * - `device_label` (`&str`): the name of the phone.
 * - `subject` (`Option<&str>`): what the quiz is about. It goes into the prompt.
 * - `locale` (`Option<&str>`): the language of the phone.
 * - `meta` (`&Value`): any JSON object the app wants to keep.
 *
 * Returns:
 * `sqlx::Result<Uuid>`: the id Postgres gave it.
 */
pub(crate) async fn create_session(
    pool: &PgPool,
    user: Uuid,
    device_label: &str,
    subject: Option<&str>,
    locale: Option<&str>,
    meta: &Value,
) -> sqlx::Result<Uuid> {
    let row = sqlx::query(
        "insert into sessions (user_id, device_label, subject, locale, meta) values ($1, $2, $3, $4, $5) returning id",
    )
    .bind(user)
    .bind(device_label)
    .bind(subject)
    .bind(locale)
    .bind(meta)
    .fetch_one(pool)
    .await?;
    Ok(row.get("id"))
}

/**
 * One session as the API shows it.
 *
 * `get_session` calls it first, and it answers the question of ownership on the way. The user is part of the condition,
 * so a session of somebody else looks like one that does not exist. `ask_results` then reads the asks without checking
 * again. The JSON is made by Postgres and goes to the phone as it is.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `id` (`Uuid`): the session.
 * - `user` (`Uuid`): who asks for it.
 *
 * Returns:
 * `sqlx::Result<Option<Value>>`: `None` when there is none, or when it is not this user's.
 */
pub(crate) async fn session(pool: &PgPool, id: Uuid, user: Uuid) -> sqlx::Result<Option<Value>> {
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

/**
 * What an ask needs to know about its session, whoever asks: the caller compares the owner.
 *
 * `decide` calls it when a session is not in memory. That is rare, because `load_sessions` has read all of them at
 * startup and the route `create_session` adds each new one. The ask has to wait for this query, and its log line says
 * so in `db_before_model`. What comes back is kept, so the next ask in the session finds it in memory.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `id` (`Uuid`): the session.
 *
 * Returns:
 * `sqlx::Result<Option<(Uuid, Option<String>, bool)>>`: (owner, subject, ended), `None` for an unknown session.
 */
pub(crate) async fn session_info(pool: &PgPool, id: Uuid) -> sqlx::Result<Option<(Uuid, Option<String>, bool)>> {
    let row = sqlx::query("select user_id, subject, ended_at is not null as ended from sessions where id = $1")
        .bind(id)
        .fetch_optional(pool)
        .await?;
    Ok(row.map(|r| (r.get("user_id"), r.get("subject"), r.get("ended"))))
}

/**
 * Ends a session and reads its summary. A second call keeps the first end time.
 *
 * The route `end_session` calls it and changes the copy in memory afterwards. If the session belongs to somebody else,
 * the first statement changes nothing and the second one finds nothing, which the phone sees as a 404. The numbers come
 * from the view `session_summary`, a stored query that the Python relay uses for the history as well.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `id` (`Uuid`): the session.
 * - `user` (`Uuid`): its owner: nobody else can end it.
 *
 * Returns:
 * `sqlx::Result<Option<Value>>`: counts, median times and cost; `None` when there is none, or it is not this user's.
 */
pub(crate) async fn end_session(pool: &PgPool, id: Uuid, user: Uuid) -> sqlx::Result<Option<Value>> {
    sqlx::query("update sessions set ended_at = coalesce(ended_at, now()) where id = $1 and user_id = $2")
        .bind(id)
        .bind(user)
        .execute(pool)
        .await?;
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

/** The row of an ask whose model call has just started. */
pub(crate) struct Pending<'a> {
    pub(crate) ask_id: Uuid,
    pub(crate) session: Uuid,
    pub(crate) key: Uuid,
    pub(crate) deadline_s: f64,
    pub(crate) note: Option<&'a str>,
    pub(crate) client_prep_ms: Option<i32>,
    pub(crate) overhead_ms: i32,
    pub(crate) pre_model_us: i32,
    pub(crate) model: &'a str,
}

/**
 * Writes the pending row. The next run of an ask that is not settled takes over the row of its key.
 *
 * The row keeps its id, its `llm_calls` and nothing else: the rest is the new request's, or empty again. `excluded`
 * is the row that would have been inserted, the defaults of the columns not named here included.
 *
 * The task that `spawn_pending_row` starts runs it while the model is already at work, so no answer waits for it. Until
 * `finish_ask` comes, this row is all that the database knows of the ask. After a crash it is what `load_keys` finds at
 * the next start. Two runs of one key never write here at the same time, because `decide` lets only one flight stand
 * under a key.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `p` (`&Pending<'_>`): the ask, before its model has answered.
 *
 * Returns:
 * `sqlx::Result<()>`: on an error there is no row for `finish_ask` to complete.
 */
pub(crate) async fn insert_ask(pool: &PgPool, p: &Pending<'_>) -> sqlx::Result<()> {
    sqlx::query(
        "insert into asks (id, session_id, client_id, deadline_s, note, client_prep_ms, overhead_ms, model, pre_model_us) \
         values ($1, $2, $3, $4::float8, $5, $6, $7, $8, $9) \
         on conflict (client_id) do update set session_id = excluded.session_id, deadline_s = excluded.deadline_s, \
           note = excluded.note, images = excluded.images, status = excluded.status, issues = excluded.issues, \
           client_prep_ms = excluded.client_prep_ms, overhead_ms = excluded.overhead_ms, ttfa_ms = excluded.ttfa_ms, \
           total_ms = excluded.total_ms, model = excluded.model, created_at = excluded.created_at, \
           answered_at = excluded.answered_at, pre_model_us = excluded.pre_model_us",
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

/** The llm_calls row of one model call. Its times count from the start of that call. */
pub(crate) struct Call<'a> {
    pub(crate) provider: &'a str,
    pub(crate) model: &'a str,
    pub(crate) effort: Option<&'a str>,
    pub(crate) status: &'a str, // ok | refused | error | timeout
    pub(crate) ttfa_ms: Option<i32>,
    pub(crate) latency_ms: i32,
    pub(crate) input_tokens: Option<i32>,
    pub(crate) output_tokens: Option<i32>,
    pub(crate) cost_usd: Option<f64>,
    pub(crate) error: Option<&'a str>,
}

/** Everything there is to store once an ask has ended. Its own times count from the start of the handler. */
pub(crate) struct Finished<'a> {
    pub(crate) key: Uuid,
    pub(crate) session: Uuid,
    pub(crate) user: Uuid,
    pub(crate) status: &'a str,
    pub(crate) issues: &'a [String],
    pub(crate) ttfa_ms: Option<i32>,
    pub(crate) total_ms: i32,
    pub(crate) model: &'a str,
    pub(crate) images: &'a [Value],
    pub(crate) questions: &'a [Value],
    pub(crate) call: Call<'a>,
}

/**
 * Stores how an ask ended, in one transaction: the llm_calls row (always), its questions, where its photos are,
 * and its final state.
 *
 * `run_ask` calls it when the review is out and the photos are stored or given up, and `done` waits for it. A phone
 * that reads `done` may therefore ask for the history at once and finds the result there. Thanks to the transaction
 * nobody ever sees half of an ask: first it is pending, then it is complete with all its questions. They have no vector
 * for the search yet. The Python relay looks for such rows at regular intervals and adds it, in `backfill_embeddings`.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `f` (`&Finished<'_>`): the result. Its key finds the pending row.
 *
 * Returns:
 * `sqlx::Result<()>`: on an error nothing is stored and the ask stays pending.
 */
pub(crate) async fn finish_ask(pool: &PgPool, f: &Finished<'_>) -> sqlx::Result<()> {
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
    .bind(serde_json::json!(f.images))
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

/** Asks in the AskResult shape of the API, as one JSON array. The caller adds the condition on `a`, then `) t`. */
const ASK_RESULTS: &str = "select coalesce(json_agg(t order by t.created_at), '[]'::json) as j from ( \
    select a.id as ask_id, a.status, a.deadline_s, a.ttfa_ms, a.total_ms, a.overhead_ms, a.model, a.issues, a.created_at, \
      coalesce((select json_agg(json_build_object('id', q.id, 'index', q.idx, 'kind', q.kind, 'lang', q.lang, \
        'question_text', q.question_text, 'choices', q.choices, 'answer', q.answer, 'answer_text', q.answer_text, \
        'accepted', q.accepted, 'explanation', q.explanation, 'confidence', q.confidence) order by q.idx) \
        from questions q where q.ask_id = a.id), '[]'::json) as questions \
    from asks a where ";

/**
 * The stored asks of a session with their questions, oldest first.
 *
 * `get_session` calls it after `session`, which has looked at the owner. An ask that is still running is in the list as
 * pending, without questions. The text of the query is shared with `ask_result`, so an ask looks the same in the
 * history and in a replay. Postgres puts the asks and their questions together in one round trip, while the Python
 * relay asks twice and joins them itself.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `session` (`Uuid`): the session. Its owner is not checked here.
 *
 * Returns:
 * `sqlx::Result<Value>`: an array in the AskResult shape of the API.
 */
pub(crate) async fn ask_results(pool: &PgPool, session: Uuid) -> sqlx::Result<Value> {
    let row = sqlx::query(&format!("{ASK_RESULTS} a.session_id = $1) t")).bind(session).fetch_one(pool).await?;
    Ok(row.get("j"))
}

/**
 * One stored ask with its questions, for a replay.
 *
 * `replay` begins with it, where `run_ask` would call the model. `decide` has already seen in memory that the key is
 * settled and belongs to this user, so neither is checked again. If nothing comes back, somebody has deleted the ask
 * behind this relay, for instance with `app.purge`, and `replay` forgets the key.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `ask_id` (`Uuid`): the ask, known from its key.
 *
 * Returns:
 * `sqlx::Result<Option<Value>>`: the AskResult shape of the API, `None` when the ask is no longer there.
 */
pub(crate) async fn ask_result(pool: &PgPool, ask_id: Uuid) -> sqlx::Result<Option<Value>> {
    let row = sqlx::query(&format!("{ASK_RESULTS} a.id = $1) t")).bind(ask_id).fetch_one(pool).await?;
    let all: Value = row.get("j");
    Ok(all.as_array().and_then(|asks| asks.first().cloned()))
}

/**
 * Which photos of an ask are stored, for a replay that may bring the missing ones.
 *
 * `store_missing_photos` calls it when the answer and the review of a replay are out. The number of photos is compared
 * with what the phone has sent this time. The session matters as well: the missing pages are stored under the session
 * that the ask belongs to, even if the phone has opened a new one since. There `app.purge` finds them later.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `ask_id` (`Uuid`): the ask, known from its key.
 *
 * Returns:
 * `sqlx::Result<Option<(Uuid, Vec<Value>)>>`: the session of the ask, which names its photos, and `asks.images`.
 * `None` when the ask is no longer there.
 */
pub(crate) async fn ask_photos(pool: &PgPool, ask_id: Uuid) -> sqlx::Result<Option<(Uuid, Vec<Value>)>> {
    let row =
        sqlx::query("select session_id, images from asks where id = $1").bind(ask_id).fetch_optional(pool).await?;
    Ok(row.map(|r| (r.get("session_id"), r.get::<Value, _>("images").as_array().cloned().unwrap_or_default())))
}

/**
 * Records the photos that a replay stored. Two replays at once: the row never ends with fewer than it had.
 *
 * `store_missing_photos` calls it after `put_images`, also when only some of the pages got through, because what is
 * stored is worth keeping. The comparison is part of the statement, so Postgres settles the matter when two replays
 * arrive together, and this relay needs no lock for it. Afterwards `question_image` in the Python relay can show the
 * photo beside its question.
 *
 * Args:
 * - `pool` (`&PgPool`): the database.
 * - `ask_id` (`Uuid`): the ask.
 * - `images` (`&[Value]`): what `s3::put_images` returned, the pages stored earlier included.
 *
 * Returns:
 * `sqlx::Result<()>`: on an error the row is as it was.
 */
pub(crate) async fn add_photos(pool: &PgPool, ask_id: Uuid, images: &[Value]) -> sqlx::Result<()> {
    sqlx::query("update asks set images = $2 where id = $1 and jsonb_array_length(images) < jsonb_array_length($2)")
        .bind(ask_id)
        .bind(serde_json::json!(images))
        .execute(pool)
        .await
        .map(|_| ())
}
