//! The ask path: POST /v1/sessions/{id}/asks, answered as a Server-Sent Events stream.
//! The same contract as relay/app/main.py: docs/BUILD_PLAN.md §4.3 and §6.

use std::{
    collections::VecDeque,
    convert::Infallible,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use axum::{
    body::{Body, Bytes},
    extract::{Extension, Path, State},
    http::{header, HeaderMap, StatusCode},
    response::Response,
};
use futures_util::{stream, Stream};
use memchr::memmem;
use serde_json::{json, Value};
use tokio::sync::{mpsc, Notify};
use uuid::Uuid;

use crate::{auth, config::DEADLINES, error, llm, s3, store, timing::Stopwatch, Arrival, KeyState, SessionInfo, Shared};

// -------------------------------------------------------------------------------- flights

/// One ask in flight: its SSE events so far, replayable to any request with the same key.
pub struct Flight {
    state: Mutex<(Vec<Bytes>, bool)>, // events, finished
    wake: Notify,
}

impl Flight {
    pub fn new() -> Arc<Flight> {
        Arc::new(Flight { state: Mutex::new((Vec::new(), false)), wake: Notify::new() })
    }

    pub fn emit(&self, name: &str, data: &Value) {
        self.state.lock().unwrap().0.push(Bytes::from(format!("event: {name}\ndata: {data}\n\n")));
        self.wake.notify_waiters();
    }

    pub fn finish(&self) {
        self.state.lock().unwrap().1 = true;
        self.wake.notify_waiters();
    }

    /// Every event from the first one, then the live ones, until the flight is finished.
    pub fn stream(self: Arc<Self>) -> impl Stream<Item = Result<Bytes, Infallible>> + Send {
        stream::unfold((self, 0usize, VecDeque::<Bytes>::new(), false), |(flight, mut sent, mut queue, mut done)| async move {
            loop {
                if let Some(chunk) = queue.pop_front() {
                    return Some((Ok(chunk), (flight, sent, queue, done)));
                }
                if done {
                    return None;
                }
                let woken = flight.wake.notified();
                tokio::pin!(woken);
                woken.as_mut().enable(); // registered before the state is read: no wake-up can be lost
                {
                    let state = flight.state.lock().unwrap();
                    queue.extend(state.0[sent..].iter().cloned());
                    sent = state.0.len();
                    done = state.1;
                }
                if queue.is_empty() && !done {
                    woken.await;
                }
            }
        })
    }
}

fn sse(flight: Arc<Flight>) -> Response {
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "text/event-stream")
        .header(header::CACHE_CONTROL, "no-cache")
        .header("x-accel-buffering", "no")
        .body(Body::from_stream(flight.stream()))
        .expect("static headers")
}

/// Whatever happens to the ask, its stream ends and its key does not stay "in flight".
struct Guard {
    app: Shared,
    key: Uuid,
    flight: Arc<Flight>,
}

impl Drop for Guard {
    fn drop(&mut self) {
        self.flight.finish();
        let mut keys = self.app.keys.lock().unwrap();
        if matches!(keys.get(&self.key), Some(KeyState::InFlight(flight)) if Arc::ptr_eq(flight, &self.flight)) {
            keys.remove(&self.key);
        }
    }
}

// ------------------------------------------------------------------------- the upload form

struct Form {
    deadline: Option<String>,
    note: Option<String>,
    images: Vec<Bytes>,
}

/// The value of `name="…"` in a part's headers, not the tail of `filename="…"`.
fn field_name(head: &str) -> &str {
    let mut from = 0;
    while let Some(found) = head[from..].find("name=\"") {
        let at = from + found;
        let rest = &head[at + 6..];
        if at == 0 || !head.as_bytes()[at - 1].is_ascii_alphabetic() {
            return rest.split('"').next().unwrap_or("");
        }
        from = at + 6;
    }
    ""
}

/// multipart/form-data split in memory. The photos are slices of the request body: no copy.
fn parse_multipart(content_type: &str, body: &Bytes) -> Option<Form> {
    let boundary = content_type.split("boundary=").nth(1)?.split(';').next()?.trim().trim_matches('"');
    if boundary.is_empty() {
        return None;
    }
    let delimiter = format!("--{boundary}");
    let cuts: Vec<usize> = memmem::find_iter(body, delimiter.as_bytes()).collect();
    let mut form = Form { deadline: None, note: None, images: Vec::new() };
    for pair in cuts.windows(2) {
        let part = body.slice(pair[0] + delimiter.len()..pair[1]);
        let Some(split) = memmem::find(&part, b"\r\n\r\n") else { continue };
        if part.len() < split + 6 {
            continue;
        }
        let data = part.slice(split + 4..part.len() - 2);
        let head = String::from_utf8_lossy(&part[..split]);
        match field_name(&head) {
            "deadline_s" => form.deadline = Some(String::from_utf8_lossy(&data).trim().to_string()),
            "note" => form.note = Some(String::from_utf8_lossy(&data).into_owned()),
            "images" => form.images.push(data),
            _ => {}
        }
    }
    Some(form)
}

// ------------------------------------------------------------------------------ the route

enum Decision {
    Join(Arc<Flight>),
    Replay { flight: Arc<Flight>, ask_id: Uuid },
    Run { flight: Arc<Flight>, ask_id: Uuid, subject: Option<String> },
    Refuse(Response),
}

/// No database round trip before the model call: this relay is the only writer of asks (a lock
/// enforces it) and it loaded every key at startup, so its memory is the authority.
async fn decide(app: &Shared, key: Uuid, user: &auth::User, session: Uuid, db_calls: &mut u32) -> Decision {
    let conflict = || Decision::Refuse(error(StatusCode::CONFLICT, "this Idempotency-Key belongs to another ask"));
    match app.keys.lock().unwrap().get(&key) {
        Some(KeyState::InFlight(flight)) => return Decision::Join(flight.clone()),
        Some(KeyState::Stored { user: owner, .. }) if *owner != user.id => return conflict(),
        Some(KeyState::Stored { ask_id, pending: false, .. }) => return Decision::Replay { flight: Flight::new(), ask_id: *ask_id },
        _ => {} // a new key, or one left pending by a relay that died
    }
    let known = app.sessions.read().unwrap().get(&session).cloned();
    let info = match known {
        Some(info) => Some(info),
        None => {
            *db_calls += 1; // a session this relay has not seen yet costs one lookup, once
            match store::session_info(&app.pool, session).await {
                Ok(Some((user, subject, ended))) => {
                    let info = SessionInfo { user, subject, ended };
                    app.sessions.write().unwrap().insert(session, info.clone());
                    Some(info)
                }
                Ok(None) => None,
                Err(_) => return Decision::Refuse(error(StatusCode::INTERNAL_SERVER_ERROR, "the relay could not start this ask")),
            }
        }
    };
    let Some(info) = info.filter(|info| info.user == user.id) else {
        return Decision::Refuse(error(StatusCode::NOT_FOUND, "unknown session"));
    };
    if info.ended {
        return Decision::Refuse(error(StatusCode::CONFLICT, "this session has ended"));
    }
    let mut keys = app.keys.lock().unwrap(); // decided and inserted under one lock: one flight per key
    let ask_id = match keys.get(&key) {
        Some(KeyState::InFlight(flight)) => return Decision::Join(flight.clone()),
        Some(KeyState::Stored { user: owner, .. }) if *owner != user.id => return conflict(),
        Some(KeyState::Stored { ask_id, pending: false, .. }) => return Decision::Replay { flight: Flight::new(), ask_id: *ask_id },
        Some(KeyState::Stored { ask_id, .. }) => *ask_id,
        None => Uuid::new_v4(),
    };
    let flight = Flight::new();
    keys.insert(key, KeyState::InFlight(flight.clone()));
    Decision::Run { flight, ask_id, subject: info.subject }
}

pub async fn create_ask(
    State(app): State<Shared>,
    Path(session): Path<String>,
    Extension(arrival): Extension<Arrival>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let t0 = Instant::now();
    let mut watch = Stopwatch::since(arrival.0);
    watch.lap("body"); // the upload: it is read before this handler starts
    let mut db_calls = 0u32; // database round trips this ask waits for before the model call
    let user = match auth::current_user(&app, &headers, &mut db_calls).await {
        Ok(user) => user,
        Err(denied) => return denied,
    };
    watch.lap("auth");
    let invalid = |detail: &str| error(StatusCode::UNPROCESSABLE_ENTITY, detail);
    let Ok(session) = Uuid::parse_str(&session) else { return invalid("the session id must be a UUID") };
    let text = |name: &str| headers.get(name).and_then(|value| value.to_str().ok());
    let Some(key) = text("idempotency-key").and_then(|value| Uuid::parse_str(value.trim()).ok()) else {
        return invalid("Idempotency-Key must be a UUID");
    };
    let prep_ms = text("x-client-prep-ms").and_then(|value| value.trim().parse::<i32>().ok());
    let Some(form) = parse_multipart(text("content-type").unwrap_or(""), &body) else {
        return invalid("multipart/form-data expected");
    };
    let deadline = match form.deadline.as_deref().map(str::parse::<f64>) {
        None => app.cfg.default_deadline,
        Some(Ok(deadline)) => deadline,
        Some(Err(_)) => return invalid("deadline_s must be a number"),
    };
    if !DEADLINES.iter().any(|tier| f64::from(*tier) == deadline) {
        return invalid(&format!("deadline_s must be one of {DEADLINES:?}"));
    }
    if form.images.is_empty() || form.images.len() > app.cfg.max_images {
        return invalid(&format!("send 1 to {} images", app.cfg.max_images));
    }
    for image in &form.images {
        if image.len() > app.cfg.max_image_bytes {
            return error(StatusCode::PAYLOAD_TOO_LARGE, "image too large");
        }
        if !image.starts_with(&[0xff, 0xd8, 0xff]) {
            return error(StatusCode::UNSUPPORTED_MEDIA_TYPE, "images must be JPEG");
        }
    }
    watch.lap("form");

    let decision = decide(&app, key, &user, session, &mut db_calls).await;
    watch.lap("decide");
    match decision {
        Decision::Refuse(response) => response,
        Decision::Join(flight) => sse(flight),
        Decision::Replay { flight, ask_id } => {
            let guard = Guard { app: app.clone(), key, flight: flight.clone() };
            match store::ask_result(&app.pool, ask_id).await {
                Ok(Some(ask)) => replay(&flight, ask),
                _ => flight.emit("done", &json!({"status": "failed", "issues": ["the stored result could not be read"]})),
            }
            drop(guard);
            sse(flight)
        }
        Decision::Run { flight, ask_id, subject } => {
            let ask = Ask { key, user, session, subject, images: form.images, deadline, note: form.note, prep_ms, t0, watch, ask_id, db_calls };
            tokio::spawn(run_ask(app.clone(), flight.clone(), ask));
            sse(flight)
        }
    }
}

// -------------------------------------------------------------------------------- the ask

struct Ask {
    key: Uuid,
    user: auth::User,
    session: Uuid,
    subject: Option<String>,
    images: Vec<Bytes>,
    deadline: f64,
    note: Option<String>,
    prep_ms: Option<i32>,
    t0: Instant,
    watch: Stopwatch, // started when the request's headers arrived
    ask_id: Uuid,
    db_calls: u32,
}

fn text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

fn confidence(entry: &Value) -> f64 {
    let raw = match entry.get("confidence") {
        Some(Value::Number(n)) => n.as_f64(),
        Some(Value::String(s)) => s.parse().ok(),
        Some(_) => None,
        None => Some(0.5),
    };
    raw.filter(|c| c.is_finite()).map(|c| c.clamp(0.0, 1.0)).unwrap_or(0.5)
}

/// Pair answers[i] with reviews[i] into the Question shape of the API.
fn build_questions(data: Option<&Value>) -> (Vec<Value>, Vec<String>) {
    let Some(data) = data else { return (Vec::new(), Vec::new()) };
    let none = Vec::new();
    let answers = data["answers"].as_array().unwrap_or(&none);
    let reviews = data["reviews"].as_array().unwrap_or(&none);
    let mut questions = Vec::new();
    for (i, entry) in answers.iter().enumerate() {
        let review = reviews.get(i).filter(|r| r.is_object()).cloned().unwrap_or_else(|| json!({}));
        let answer = if entry.is_object() { text(&entry["answer"]) } else { text(entry) };
        let choices: Vec<Value> = review["choices"]
            .as_array()
            .unwrap_or(&none)
            .iter()
            .filter(|c| c.is_object())
            .map(|c| json!({"label": text(&c["label"]), "text": text(&c["text"]), "key_error": text(&c["key_error"])}))
            .collect();
        let kind = match review["kind"].as_str() {
            Some(kind @ ("mcq" | "blank")) => kind,
            _ if !choices.is_empty() => "mcq",
            _ => "blank",
        };
        let lang = review["lang"].as_str().filter(|lang| matches!(*lang, "fr" | "en")).unwrap_or("other");
        let accepted: Vec<String> = review["accepted"].as_array().unwrap_or(&none).iter().map(text).collect();
        questions.push(json!({
            "id": Uuid::new_v4().to_string(),
            "index": i + 1,
            "kind": kind,
            "lang": lang,
            "question_text": text(&review["question_text"]),
            "choices": choices,
            "answer": answer.trim(),
            "answer_text": text(&review["answer_text"]),
            "accepted": accepted,
            "explanation": text(&review["explanation"]),
            "confidence": confidence(if entry.is_object() { entry } else { &Value::Null }),
        }));
    }
    let issues = data["issues"].as_array().unwrap_or(&none).iter().map(text).collect();
    (questions, issues)
}

fn answer_event(answers: &[Value], ttfa_ms: i32, deadline: f64) -> Value {
    let out: Vec<Value> = answers
        .iter()
        .enumerate()
        .map(|(i, entry)| {
            let answer = if entry.is_object() { text(&entry["answer"]) } else { text(entry) };
            json!({"index": i + 1, "answer": answer.trim(), "confidence": confidence(if entry.is_object() { entry } else { &Value::Null })})
        })
        .collect();
    json!({"answers": out, "ttfa_ms": ttfa_ms, "late": f64::from(ttfa_ms) > deadline * 1000.0})
}

/// A finished ask, sent again as the same events. No model call.
fn replay(flight: &Flight, mut ask: Value) {
    let questions = ask.as_object_mut().and_then(|a| a.remove("questions")).unwrap_or_else(|| json!([]));
    flight.emit("accepted", &json!({"ask_id": ask["ask_id"], "deadline_s": ask["deadline_s"], "model": ask["model"]}));
    if let Some(list) = questions.as_array().filter(|list| !list.is_empty()) {
        let answers: Vec<Value> = list.iter().map(|q| json!({"index": q["index"], "answer": q["answer"], "confidence": q["confidence"]})).collect();
        flight.emit("answer", &json!({"answers": answers, "ttfa_ms": ask["ttfa_ms"], "late": ask["status"] == "late"}));
        flight.emit("review", &json!({"questions": questions, "issues": ask["issues"]}));
    }
    flight.emit("done", &ask);
}

/// The ask itself. Runs as its own task: a phone that disconnects doesn't cancel it.
async fn run_ask(app: Shared, flight: Arc<Flight>, a: Ask) {
    let guard = Guard { app: app.clone(), key: a.key, flight: flight.clone() };
    let mut watch = a.watch;
    let ms = || a.t0.elapsed().as_millis() as i32;
    let profile = app.cfg.profile_for(a.deadline).clone();
    flight.emit("accepted", &json!({"ask_id": a.ask_id.to_string(), "deadline_s": a.deadline, "model": profile.model}));
    let overhead_ms = ms(); // the handler's part of what the relay did before the model call
    watch.lap("start"); // the hand-over to this task, and the `accepted` event
    let pre_model_us = watch.total().as_micros() as i32; // all of it

    // Beside the model call, never before it: the pending row.
    let pending = tokio::spawn({
        let (app, model, note) = (app.clone(), profile.model.clone(), a.note.clone());
        let (ask_id, session, key, deadline_s, client_prep_ms) = (a.ask_id, a.session, a.key, a.deadline, a.prep_ms);
        async move {
            let row = store::Pending { ask_id, session, key, deadline_s, note: note.as_deref(), client_prep_ms, overhead_ms, pre_model_us, model: &model };
            store::insert_ask(&app.pool, &row).await
        }
    });
    // The photo waits for the answer. Uploaded beside the call, it competes with the asks that
    // arrive in the same burst: "beside" for this ask is "in front" for the next one.
    let upload = || {
        let (app, images, session, ask_id) = (app.clone(), a.images.clone(), a.session, a.ask_id);
        tokio::spawn(async move { s3::put_images(&app.http, &app.cfg, session, ask_id, &images).await })
    };
    let mut uploading = None;

    let answered = Arc::new(AtomicBool::new(false));
    let watcher = tokio::spawn({
        let (flight, answered, deadline) = (flight.clone(), answered.clone(), a.deadline);
        let wait = Duration::from_secs_f64((deadline - a.t0.elapsed().as_secs_f64()).max(0.0));
        async move {
            tokio::time::sleep(wait).await;
            if !answered.load(Ordering::SeqCst) {
                flight.emit("timeout", &json!({"deadline_s": deadline}));
            }
        }
    });

    let (tx, mut rx) = mpsc::channel(4);
    let t_llm = Instant::now();
    let request = llm::Request { images: a.images.clone(), profile: profile.clone(), note: a.note.clone(), subject: a.subject.clone() };
    let model = tokio::spawn(llm::stream_answer(app.clone(), request, tx));
    let cap = tokio::time::sleep(Duration::from_secs_f64((a.deadline + app.cfg.grace - a.t0.elapsed().as_secs_f64()).max(0.1)));
    tokio::pin!(cap);
    let (mut ttfa_ms, mut llm_ttfa_ms, mut fin) = (None, None, None);
    loop {
        tokio::select! {
            event = rx.recv() => match event {
                Some(llm::Event::Answers(answers)) if ttfa_ms.is_none() && !answers.is_empty() => {
                    answered.store(true, Ordering::SeqCst);
                    ttfa_ms = Some(ms());
                    llm_ttfa_ms = Some(t_llm.elapsed().as_millis() as i32);
                    flight.emit("answer", &answer_event(&answers, ms(), a.deadline));
                    uploading.get_or_insert_with(&upload);
                    watch.lap("answer"); // the model's time, up to the end of its answers
                }
                Some(llm::Event::Answers(_)) => {}
                Some(llm::Event::Final(result)) => { fin = Some(result); break }
                None => break,
            },
            _ = &mut cap => {
                model.abort();
                fin = Some(llm::Final::failed("timeout", &profile.model, format!("no reply within {} s", a.deadline + app.cfg.grace)));
                break
            }
        }
    }
    watcher.abort();
    let fin = fin.unwrap_or_else(|| llm::Final::failed("error", &profile.model, "the model stream ended without a result".into()));
    let (total_ms, latency_ms) = (ms(), t_llm.elapsed().as_millis() as i32);

    let (questions, mut issues) = build_questions(if fin.status == "ok" { fin.data.as_ref() } else { None });
    if fin.status == "ok" && !questions.is_empty() && ttfa_ms.is_none() {
        // the scanner missed it: answer now
        answered.store(true, Ordering::SeqCst);
        (ttfa_ms, llm_ttfa_ms) = (Some(total_ms), Some(latency_ms));
        let answers = fin.data.as_ref().and_then(|d| d["answers"].as_array().cloned()).unwrap_or_default();
        flight.emit("answer", &answer_event(&answers, total_ms, a.deadline));
    }
    let status = if fin.status == "refused" {
        issues = vec![fin.error.clone().unwrap_or_else(|| "refused".into())];
        "refused"
    } else if fin.status != "ok" {
        issues = vec![fin.error.clone().unwrap_or_else(|| fin.status.to_string())];
        "failed"
    } else if questions.is_empty() {
        if issues.is_empty() {
            issues = vec!["no legible question in the photo".into()];
        }
        "failed"
    } else {
        flight.emit("review", &json!({"questions": questions, "issues": issues}));
        if f64::from(ttfa_ms.unwrap_or(total_ms)) > a.deadline * 1000.0 { "late" } else { "answered" }
    };

    watch.lap("review"); // the rest of the model's reply; all of it when no early answer came
    let images = uploading.unwrap_or_else(&upload).await.unwrap_or_else(|_| json!([])); // no early answer: the photo is still kept
    let row_exists = matches!(pending.await, Ok(Ok(())));
    let stored: Result<(), String> = async {
        if !row_exists {
            return Err("the pending row could not be written".to_string());
        }
        let call = store::Call {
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
        };
        let finished = store::Finished { key: a.key, session: a.session, user: a.user.id, status, issues: &issues, ttfa_ms, total_ms, model: &fin.model, images: &images, questions: &questions, call };
        store::finish_ask(&app.pool, &finished).await.map_err(|e| e.to_string())
    }
    .await;
    if let Err(problem) = &stored {
        eprintln!("ask {}: result not stored: {problem}", a.ask_id);
        issues.push("the relay could not store this result".into());
    }

    watch.lap("store"); // the photo, then the transaction
    flight.emit("done", &json!({
        "ask_id": a.ask_id.to_string(), "status": status, "deadline_s": a.deadline, "ttfa_ms": ttfa_ms,
        "total_ms": total_ms, "overhead_ms": overhead_ms, "model": fin.model, "issues": issues,
    }));
    // One line per ask: ids, model, status, timings. Never images, question text, answers or tokens.
    eprintln!(
        "ask user={} ask={} deadline={}s model={} status={status} ttfa_ms={} total_ms={total_ms} overhead_ms={overhead_ms} pre_model_us={pre_model_us} db_before_model={} stages={}",
        a.user.name, a.ask_id, a.deadline, fin.model, ttfa_ms.map_or("None".to_string(), |t| t.to_string()), a.db_calls, watch
    );
    if row_exists {
        // What the database now holds under this key. If only the pending row made it, a retry
        // runs the ask again under the same id.
        app.keys.lock().unwrap().insert(a.key, KeyState::Stored { ask_id: a.ask_id, pending: stored.is_err(), user: a.user.id });
    }
    drop(guard); // ends the stream; forgets the key unless it was just recorded as stored
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multipart_is_split_without_touching_the_photos() {
        let photo = b"\xff\xd8\xff\xe0 binary --not-a-boundary \r\n\r\n more".to_vec();
        let mut body = b"--XYZ\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n10\r\n".to_vec();
        body.extend_from_slice(b"--XYZ\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nfake:ttfa=0.4\r\n");
        for _ in 0..2 {
            body.extend_from_slice(b"--XYZ\r\nContent-Disposition: form-data; filename=\"q.jpg\"; name=\"images\"\r\nContent-Type: image/jpeg\r\n\r\n");
            body.extend_from_slice(&photo);
            body.extend_from_slice(b"\r\n");
        }
        body.extend_from_slice(b"--XYZ--\r\n");
        let form = parse_multipart("multipart/form-data; boundary=XYZ", &Bytes::from(body)).unwrap();
        assert_eq!(form.deadline.as_deref(), Some("10"));
        assert_eq!(form.note.as_deref(), Some("fake:ttfa=0.4"));
        assert_eq!(form.images.len(), 2);
        assert_eq!(&form.images[1][..], &photo[..]);
        assert!(parse_multipart("application/json", &Bytes::new()).is_none());
    }

    #[test]
    fn answers_are_paired_with_reviews() {
        let data = json!({"answers": [{"answer": " B ", "confidence": 1.7}, "Au"],
            "reviews": [{"kind": "mcq", "lang": "fr", "question_text": "Q", "choices": [{"label": "A", "text": "x", "key_error": "e"}], "answer_text": "y"}, 7],
            "issues": ["blurry"]});
        let (questions, issues) = build_questions(Some(&data));
        assert_eq!(issues, vec!["blurry"]);
        assert_eq!(questions[0]["answer"], "B");
        assert_eq!(questions[0]["confidence"], 1.0);
        assert_eq!(questions[0]["kind"], "mcq");
        assert_eq!(questions[0]["choices"][0]["key_error"], "e");
        assert_eq!(questions[1]["answer"], "Au");
        assert_eq!(questions[1]["kind"], "blank");
        assert_eq!(questions[1]["lang"], "other");
        assert_eq!(questions[1]["confidence"], 0.5);
        assert_eq!(questions[1]["index"], 2);
        assert!(build_questions(None).0.is_empty());
        let event = answer_event(data["answers"].as_array().unwrap(), 12_000, 10.0);
        assert_eq!(event["late"], true);
        assert_eq!(event["answers"][1], json!({"index": 2, "answer": "Au", "confidence": 0.5}));
    }
}
