//! The ask itself: one model call, its events on the stream, its rows in the database.

use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

use axum::body::Bytes;
use serde_json::{json, Value};
use tokio::{sync::mpsc, task::JoinHandle};
use uuid::Uuid;

use super::{
    flight::{Flight, Guard},
    questions::{answer_event, build_questions},
};
use crate::{
    app::{KeyState, Shared},
    auth::User,
    llm, s3, store,
    timing::Stopwatch,
};

/** One ask to run, as the route read it. */
pub(super) struct Ask {
    pub(super) key: Uuid,
    pub(super) user: User,
    pub(super) session: Uuid,
    pub(super) subject: Option<String>,
    pub(super) images: Vec<Bytes>,
    pub(super) deadline: f64, // seconds after t0
    pub(super) note: Option<String>,
    pub(super) prep_ms: Option<i32>,
    pub(super) t0: Instant, // when the handler started: the deadline, ttfa_ms and total_ms count from here
    pub(super) watch: Stopwatch, // started when the request's headers arrived
    pub(super) ask_id: Uuid,
    pub(super) db_calls: u32,
}

/**
 * Sends a finished ask again, from storage, as the same events. No model call.
 *
 * Photos that are missing in the photo store are stored now, from this request, which carries them again: once the
 * answer and the review are out, and before `done`. A `timeout` is not stored, so not sent again.
 *
 * When `decide` has found the key settled, `create_ask` starts it as a task, a piece of work that runs beside the
 * request, and `sse` reads its flight at the same time. It serves a phone that lost the connection before it read
 * `done`, and one that sends its photos again because they could not be stored (`AppModel.resendPhotos`). The stored
 * ask comes from `ask_result`, then the events go out in the usual order. If the ask has been deleted meanwhile, the
 * session and the key are forgotten, each under its own lock, and the phone's next try starts afresh. Whatever happens,
 * `Guard` closes the stream at the end.
 *
 * Args:
 * - `app` (`Shared`): the state of the relay.
 * - `flight` (`Arc<Flight>`): the stream of this one request. It names the ask.
 * - `key` (`Uuid`): its Idempotency-Key.
 * - `session` (`Uuid`): the session named in the path. The ask may belong to an older one.
 * - `images` (`Vec<Bytes>`): the photos of this request.
 */
pub(super) async fn replay(app: Shared, flight: Arc<Flight>, key: Uuid, session: Uuid, images: Vec<Bytes>) {
    let _guard = Guard { app: app.clone(), key, flight: flight.clone() };
    let stored = store::ask_result(&app.pool, flight.ask_id).await;
    let Ok(Some(mut ask)) = stored else {
        if stored.is_ok() {
            // The ask was deleted with its session, behind this relay (app.purge): the key is new again, and the next
            // ask looks the session up.
            app.sessions.write().unwrap().remove(&session);
            let mut keys = app.keys.lock().unwrap();
            if matches!(keys.get(&key), Some(KeyState::Stored { ask_id, .. }) if *ask_id == flight.ask_id) {
                keys.remove(&key);
            }
        }
        let issues = ["the stored result could not be read"];
        return flight.emit("done", &json!({"status": "failed", "issues": issues, "photos_stored": false}));
    };
    let questions = ask.as_object_mut().and_then(|a| a.remove("questions")).unwrap_or_else(|| json!([]));
    flight.emit("accepted", &json!({"ask_id": ask["ask_id"], "deadline_s": ask["deadline_s"], "model": ask["model"]}));
    if let Some(list) = questions.as_array().filter(|list| !list.is_empty()) {
        let answers: Vec<Value> = list
            .iter()
            .map(|q| json!({"index": q["index"], "answer": q["answer"], "confidence": q["confidence"]}))
            .collect();
        flight.emit("answer", &json!({"answers": answers, "ttfa_ms": ask["ttfa_ms"], "late": ask["status"] == "late"}));
        flight.emit("review", &json!({"questions": questions, "issues": ask["issues"]}));
    }
    ask["photos_stored"] = json!(store_missing_photos(&app, flight.ask_id, &images).await);
    flight.emit("done", &ask);
}

/**
 * Stores the photos of a finished ask that its row does not have, under the names they would have had.
 *
 * `replay` waits for it between `review` and `done`: what it returns is what `done` says in `photos_stored`. If
 * `ask_photos` shows that nothing is missing, the photo store is left alone. Otherwise `put_images` sends the missing
 * pages and `add_photos` writes them into the row. Two replays of one ask may do this at the same moment without harm,
 * because both use the same names for the photos and the row never loses a page.
 *
 * Args:
 * - `app` (`&Shared`): the database and the photo store.
 * - `ask_id` (`Uuid`): the ask.
 * - `images` (`&[Bytes]`): all its photos, in the order of the pages.
 *
 * Returns:
 * `bool`: every photo is stored now, and the row says so.
 */
async fn store_missing_photos(app: &Shared, ask_id: Uuid, images: &[Bytes]) -> bool {
    let Ok(Some((session, stored))) = store::ask_photos(&app.pool, ask_id).await else { return false };
    if stored.len() >= images.len() {
        return true;
    }
    let stored = s3::put_images(&app.http, &app.cfg, session, ask_id, images, stored).await;
    store::add_photos(&app.pool, ask_id, &stored).await.is_ok() && stored.len() >= images.len()
}

/**
 * Writes the pending row, in a task of its own: beside the model call, never before it.
 *
 * `run_ask` calls it right after `accepted`, as the first of the tasks that run beside the model call. A handle comes
 * back at once, and `run_ask` looks at it again only when the review is out, so no answer waits for the database. The
 * row is what survives a crash: the next relay finds it at startup with `load_keys`, and when the phone tries again the
 * ask runs under the same id. If all goes well, `finish_ask` completes it.
 *
 * Args:
 * - `app` (`&Shared`): the database.
 * - `ask` (`&Ask`): the ask whose model call starts.
 * - `model` (`&str`): the model that is asked.
 * - `overhead_ms` (`i32`): the handler's part of the time before the model call, in milliseconds.
 * - `pre_model_us` (`i32`): the whole of that time, from the request's headers on, in microseconds.
 *
 * Returns:
 * `JoinHandle<sqlx::Result<()>>`: ends when the row is written. On an error the result is not stored either.
 */
fn spawn_pending_row(
    app: &Shared,
    ask: &Ask,
    model: &str,
    overhead_ms: i32,
    pre_model_us: i32,
) -> JoinHandle<sqlx::Result<()>> {
    let (app, model, note) = (app.clone(), model.to_string(), ask.note.clone());
    let (ask_id, session, key, deadline_s, client_prep_ms) =
        (ask.ask_id, ask.session, ask.key, ask.deadline, ask.prep_ms);
    tokio::spawn(async move {
        let row = store::Pending {
            ask_id,
            session,
            key,
            deadline_s,
            note: note.as_deref(),
            client_prep_ms,
            overhead_ms,
            pre_model_us,
            model: &model,
        };
        store::insert_ask(&app.pool, &row).await
    })
}

/**
 * Sends `timeout` on the stream when the deadline passes without an answer. The ask goes on.
 *
 * It is started by `run_ask` just before the model call. The task sleeps until the deadline and costs the call nothing,
 * and `run_ask` ends it as soon as the call is over. The two share a single flag, `answered`: `run_ask` raises it just
 * before it sends the answer, and a watcher that wakes up after that stays silent. On the phone `timeout` only marks
 * the question as too late, and an answer that comes afterwards is still shown. In the Python relay this is
 * `watch_deadline`.
 *
 * Args:
 * - `flight` (`&Arc<Flight>`): the stream of the ask.
 * - `answered` (`&Arc<AtomicBool>`): set once the answer is out.
 * - `ask` (`&Ask`): its deadline and its start.
 *
 * Returns:
 * `JoinHandle<()>`: the watcher, to stop once the model is done.
 */
fn spawn_deadline_watcher(flight: &Arc<Flight>, answered: &Arc<AtomicBool>, ask: &Ask) -> JoinHandle<()> {
    let (flight, answered, deadline) = (flight.clone(), answered.clone(), ask.deadline);
    let wait = Duration::from_secs_f64((deadline - ask.t0.elapsed().as_secs_f64()).max(0.0));
    tokio::spawn(async move {
        tokio::time::sleep(wait).await;
        if !answered.load(Ordering::SeqCst) {
            flight.emit("timeout", &json!({"deadline_s": deadline}));
        }
    })
}

/**
 * Sends the photos to the photo store, in a task of its own.
 *
 * The photo waits for the answer. Uploaded beside the call, it competes with the asks that
 * arrive in the same burst: "beside" for this ask is "in front" for the next one.
 *
 * `run_ask` calls it directly after the `answer` event, or after the end of the model call if there was no early
 * answer. The upload then runs in `put_images`, beside the rest of the model's reply. `run_ask` waits for it before it
 * stores the ask, so a slow photo store can delay `done`, but never the answer. Should the task break down, the ask is
 * stored without its photos, and `done` says `photos_stored: false`.
 *
 * Args:
 * - `app` (`&Shared`): the photo store.
 * - `ask` (`&Ask`): the photos and the ids that name them.
 *
 * Returns:
 * `JoinHandle<Vec<Value>>`: what `asks.images` keeps. A photo that could not be stored is missing there.
 */
fn spawn_upload(app: &Shared, ask: &Ask) -> JoinHandle<Vec<Value>> {
    let (app, images, session, ask_id) = (app.clone(), ask.images.clone(), ask.session, ask.ask_id);
    tokio::spawn(async move { s3::put_images(&app.http, &app.cfg, session, ask_id, &images, vec![]).await })
}

/**
 * How the ask ended, and what its user is told about it.
 *
 * The end of the call decides: after a timeout or an error in the reviews the ask is `failed`, even when its
 * answer went out in time.
 *
 * When the model call is over and `build_questions` has read the reply, `run_ask` asks here how the ask has ended. The
 * status then goes three ways: into the row through `finish_ask`, to the phone in `done`, and into the decision about
 * the key. After `failed` the next request with the key asks the model again, while a stored ask with any other status
 * is replayed. It is a pure calculation that touches nothing else, like `_outcome` in the Python relay.
 *
 * Args:
 * - `fin` (`&llm::Final`): the model's last word.
 * - `questions` (`&[Value]`): the questions it answered.
 * - `issues` (`Vec<String>`): what it said about the photo.
 * - `late` (`bool`): the answer came after the deadline.
 *
 * Returns:
 * `(&'static str, Vec<String>)`: the status (answered, late, refused or failed) and the issues.
 */
fn outcome(fin: &llm::Final, questions: &[Value], issues: Vec<String>, late: bool) -> (&'static str, Vec<String>) {
    let error = || vec![fin.error.clone().unwrap_or_else(|| fin.status.to_string())];
    match fin.status {
        "refused" => ("refused", error()),
        "ok" if questions.is_empty() && issues.is_empty() => {
            ("failed", vec!["no legible question in the photo".into()])
        }
        "ok" if questions.is_empty() => ("failed", issues),
        "ok" => (if late { "late" } else { "answered" }, issues),
        _ => ("failed", error()),
    }
}

/**
 * Runs the ask: the model call, its events as they come, then its rows.
 *
 * It is a task of its own: a phone that disconnects doesn't cancel it. The model has until the deadline
 * plus `REVIEW_GRACE_SECONDS`: an answer that comes late is still an answer, a reply not finished by then is cut.
 *
 * `create_ask` starts it when `decide` has put the flight under the key, and the phone reads along through `sse`. After
 * `accepted` the pending row, the watch on the deadline and the model call run side by side, as they do in the
 * `run_ask` of the Python relay. The model call reports back through a channel, a small queue between tasks: its
 * answers go out at once, and only then do the photos leave for the store. When the call is over `review` follows if
 * there are questions, and `finish_ask` stores everything once the upload and the pending row are finished. Then the
 * lock on the keys is taken for one entry, and `done` goes out last. Should the task die on the way, `Guard` ends the
 * stream and frees the key for another run.
 *
 * Args:
 * - `app` (`Shared`): the state of the relay.
 * - `flight` (`Arc<Flight>`): where the events go, already in flight under the key of the ask.
 * - `ask` (`Ask`): what to ask, for whom, and its stopwatch.
 */
pub(super) async fn run_ask(app: Shared, flight: Arc<Flight>, mut ask: Ask) {
    let _guard = Guard { app: app.clone(), key: ask.key, flight: flight.clone() };
    let ms = || ask.t0.elapsed().as_millis() as i32;
    let profile = app.cfg.profile_for(ask.deadline).clone();
    flight.emit(
        "accepted",
        &json!({"ask_id": ask.ask_id.to_string(), "deadline_s": ask.deadline, "model": profile.model}),
    );
    let overhead_ms = ms(); // the handler's part of what the relay did before the model call
    ask.watch.lap("start"); // the hand-over to this task, and the `accepted` event
    let pre_model_us = ask.watch.total().as_micros() as i32; // all of it

    // Beside the model call, never before it: the pending row, and the watch on the deadline.
    let pending = spawn_pending_row(&app, &ask, &profile.model, overhead_ms, pre_model_us);
    let answered = Arc::new(AtomicBool::new(false));
    let watcher = spawn_deadline_watcher(&flight, &answered, &ask);

    let (tx, mut rx) = mpsc::channel(4);
    let t_llm = Instant::now();
    let request = llm::Request {
        images: ask.images.clone(),
        profile: profile.clone(),
        note: ask.note.clone(),
        subject: ask.subject.clone(),
    };
    let model = tokio::spawn(llm::stream_answer(app.clone(), request, tx));
    let cap = tokio::time::sleep(Duration::from_secs_f64(
        (ask.deadline + app.cfg.grace - ask.t0.elapsed().as_secs_f64()).max(0.1),
    ));
    tokio::pin!(cap);
    let (mut uploading, mut ttfa_ms, mut llm_ttfa_ms, mut fin) = (None, None, None, None);
    loop {
        tokio::select! {
            event = rx.recv() => match event {
                Some(llm::Event::Answers(answers)) if ttfa_ms.is_none() && !answers.is_empty() => {
                    answered.store(true, Ordering::SeqCst);
                    ttfa_ms = Some(ms());
                    llm_ttfa_ms = Some(t_llm.elapsed().as_millis() as i32);
                    flight.emit("answer", &answer_event(&answers, ms(), ask.deadline));
                    uploading = Some(spawn_upload(&app, &ask)); // only now: see spawn_upload
                    ask.watch.lap("answer"); // the model's time, up to the end of its answers
                }
                Some(llm::Event::Answers(_)) => {}
                Some(llm::Event::Final(result)) => { fin = Some(result); break }
                None => break,
            },
            _ = &mut cap => {
                model.abort();
                fin = Some(llm::Final::failed("timeout", &profile.model, format!("no reply within {} s", ask.deadline + app.cfg.grace)));
                break
            }
        }
    }
    watcher.abort();
    let fin = fin.unwrap_or_else(|| {
        llm::Final::failed("error", &profile.model, "the model stream ended without a result".into())
    });
    let (total_ms, latency_ms) = (ms(), t_llm.elapsed().as_millis() as i32);

    let (questions, issues) = build_questions(if fin.status == "ok" { fin.data.as_ref() } else { None });
    if !questions.is_empty() && ttfa_ms.is_none() {
        // the scanner missed it: answer now
        answered.store(true, Ordering::SeqCst);
        (ttfa_ms, llm_ttfa_ms) = (Some(total_ms), Some(latency_ms));
        let answers = fin.data.as_ref().and_then(|d| d["answers"].as_array().cloned()).unwrap_or_default();
        flight.emit("answer", &answer_event(&answers, total_ms, ask.deadline));
    }
    let late = f64::from(ttfa_ms.unwrap_or(total_ms)) > ask.deadline * 1000.0;
    let (status, mut issues) = outcome(&fin, &questions, issues, late);
    if !questions.is_empty() {
        flight.emit("review", &json!({"questions": questions, "issues": issues}));
    }

    ask.watch.lap("review"); // the rest of the model's reply; all of it when no early answer came
    let uploading = uploading.unwrap_or_else(|| spawn_upload(&app, &ask)); // no early answer: the photo is still kept
    let images = uploading.await.unwrap_or_default();
    let row_exists = matches!(pending.await, Ok(Ok(())));
    let finished = store::Finished {
        key: ask.key,
        session: ask.session,
        user: ask.user.id,
        status,
        issues: &issues,
        ttfa_ms,
        total_ms,
        model: &fin.model,
        images: &images,
        questions: &questions,
        call: store::Call {
            provider: &app.cfg.provider,
            model: &fin.model,
            effort: profile.effort.as_deref(),
            status: fin.status,
            ttfa_ms: llm_ttfa_ms,
            latency_ms,
            input_tokens: fin.input_tokens,
            output_tokens: fin.output_tokens,
            cost_usd: fin.cost_usd,
            error: fin.error.as_deref(),
        },
    };
    let stored = if row_exists {
        store::finish_ask(&app.pool, &finished).await.map_err(|e| e.to_string())
    } else {
        Err("the pending row could not be written".to_string())
    };
    if let Err(problem) = &stored {
        eprintln!("ask {}: result not stored: {problem}", ask.ask_id);
        issues.push("the relay could not store this result".into());
    }

    // The key first, then `done`: a phone may send its next request the instant it reads that. A failure is not
    // settled, and neither is a result that is not stored: the next request runs the ask again under the same id. That
    // holds without a row too: the key keeps its id and its owner.
    let settled = stored.is_ok() && status != "failed";
    let state = KeyState::Stored { ask_id: ask.ask_id, settled, user: ask.user.id };
    app.keys.lock().unwrap().insert(ask.key, state);
    ask.watch.lap("store"); // the photo, then the transaction
    flight.emit(
        "done",
        &json!({
            "ask_id": ask.ask_id.to_string(), "status": status, "deadline_s": ask.deadline, "ttfa_ms": ttfa_ms,
            "total_ms": total_ms, "overhead_ms": overhead_ms, "model": fin.model, "issues": issues,
            "photos_stored": images.len() == ask.images.len(),
        }),
    );
    // One line per ask: ids, model, status, timings. Never images, question text, answers or tokens.
    eprintln!(
        "ask user={} ask={} deadline={}s model={} status={status} ttfa_ms={} total_ms={total_ms} overhead_ms={overhead_ms} pre_model_us={pre_model_us} db_before_model={} stages={}",
        ask.user.name, ask.ask_id, ask.deadline, fin.model, ttfa_ms.map_or("None".to_string(), |t| t.to_string()), ask.db_calls, ask.watch
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * Every way an ask ends, with the sentence its user reads.
     *
     * No model, flight or database takes part: `Final.failed` makes the model's last word for each case, and `outcome`
     * judges it. First come an answer in time, a late one, and a photo without a question, with and without a reason
     * from the model. Then the test goes through a call that was refused, one that broke and one that ran out of time.
     * It proves that the model's own words reach the user unchanged, and that of these three only a refusal keeps a
     * status of its own.
     */
    #[test]
    fn the_outcome_says_why_there_is_no_answer() {
        let ok = llm::Final { error: None, ..llm::Final::failed("ok", "fake", String::new()) };
        let (question, blurry) = ([json!({})], vec!["blurry".to_string()]);
        assert_eq!(outcome(&ok, &question, blurry.clone(), false), ("answered", blurry.clone()));
        assert_eq!(outcome(&ok, &question, vec![], true), ("late", vec![]));
        assert_eq!(outcome(&ok, &[], blurry.clone(), false), ("failed", blurry)); // the model's own reason
        assert_eq!(outcome(&ok, &[], vec![], false), ("failed", vec!["no legible question in the photo".to_string()]));
        for (status, shown) in [("refused", "refused"), ("error", "failed"), ("timeout", "failed")] {
            let fin = llm::Final::failed(status, "fake", "why".into());
            assert_eq!(outcome(&fin, &[], vec![], true), (shown, vec!["why".to_string()]));
        }
    }
}
