//! The model layer: an ask goes in, the answers come out first, then the final result.
//! Two backends: the fake model (tests, load runs) and Claude, over the Messages API.
//! It mirrors relay/app/llm.py. The rules for Claude are in CLAUDE.md, "Claude API rules".

use std::{
    sync::{
        atomic::{AtomicUsize, Ordering},
        Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

use axum::body::Bytes;
use base64::Engine;
use futures_util::StreamExt;
use memchr::memchr;
use serde_json::{json, Value};
use tokio::sync::mpsc;

use crate::{
    config::{Config, Profile},
    App, Shared,
};

const MAX_TOKENS: u32 = 16000; // a backstop: thinking counts toward it, so never lowball
const API_VERSION: &str = "2026-10-21"; // the version the Python relay's SDK sends: move them together
const FALLBACK_BETA: &str = "server-side-fallback-2026-07-01";

// USD per million tokens (input, output). Used for llm_calls.cost_usd.
// ponytail: a copy of PRICES in relay/app/llm.py. Move both to shared/ if a third copy appears.
const PRICES: [(&str, f64, f64); 6] = [
    ("claude-opus-5-5", 4.0, 20.0),
    ("claude-sonnet-5-5", 2.0, 10.0),
    ("claude-haiku-5-5", 0.10, 0.50),
    ("claude-fable-5-2", 8.0, 40.0),
    ("claude-opus-5", 5.0, 25.0),
    ("claude-opus-4-8", 5.0, 25.0),
];

pub struct Final {
    pub status: &'static str, // ok | refused | error | timeout
    pub model: String,        // the model that served: it may differ from the one asked for
    pub data: Option<Value>,  // {"answers": [...], "reviews": [...], "issues": [...]}
    pub input_tokens: Option<i32>,
    pub output_tokens: Option<i32>,
    pub cost_usd: Option<f64>,
    pub error: Option<String>,
}

impl Final {
    pub fn failed(status: &'static str, model: &str, error: String) -> Final {
        Final { status, model: model.to_string(), data: None, input_tokens: None, output_tokens: None, cost_usd: None, error: Some(error) }
    }
}

pub enum Event {
    Answers(Vec<Value>), // as early as possible
    Final(Final),
}

/// What the model call needs. Nothing here is ever logged.
pub struct Request {
    pub images: Vec<Bytes>,
    pub profile: Profile,
    pub note: Option<String>,
    pub subject: Option<String>,
}

// ----------------------------------------------------------------------------- pure helpers

/// The "answers" array, as soon as it is complete in a partial JSON reply.
/// Same cases as scan_answers() in the Python relay: shared/scanner_cases.json.
pub fn scan_answers(buf: &str) -> Option<Vec<Value>> {
    // ponytail: rescans the buffer on every delta. Fine: the array closes within a few dozen tokens.
    let key = buf.find("\"answers\"")?;
    let start = key + buf[key..].find('[')?;
    let (mut depth, mut in_string, mut escaped) = (0u32, false, false);
    for (offset, byte) in buf.as_bytes()[start..].iter().enumerate() {
        // Byte by byte is safe: quotes, brackets and backslashes never occur inside a UTF-8 sequence.
        if in_string {
            match byte {
                _ if escaped => escaped = false,
                b'\\' => escaped = true,
                b'"' => in_string = false,
                _ => {}
            }
        } else {
            match byte {
                b'"' => in_string = true,
                b'[' | b'{' => depth += 1,
                b']' | b'}' => {
                    depth = depth.saturating_sub(1);
                    if depth == 0 {
                        return serde_json::from_str::<Value>(&buf[start..=start + offset]).ok()?.as_array().cloned();
                    }
                }
                _ => {}
            }
        }
    }
    None
}

/// The model's JSON reply. Tolerates code fences or prose around the object.
pub fn parse_reply(text: &str) -> Result<Value, String> {
    match (text.find('{'), text.rfind('}')) {
        (Some(start), Some(end)) if end > start => serde_json::from_str(&text[start..=end]).map_err(|problem| problem.to_string()),
        _ => Err("no JSON object in the reply".into()),
    }
}

pub fn system_prompt(cfg: &Config, subject: Option<&str>) -> String {
    let mut parts = vec![cfg.system_prompt.clone()];
    if let Some(language) = &cfg.reply_language {
        parts.push(format!("Answer in {language}."));
    }
    if let Some(subject) = subject.filter(|subject| !subject.is_empty()) {
        parts.push(format!("Subject: {subject}."));
    }
    if cfg.structured != "schema" {
        parts.push(format!("The JSON must match this schema exactly:\n{}", cfg.answer_schema));
    }
    parts.join("\n")
}

/// Server-side refusal fallbacks exist on these Claude models. Haiku 5.5 has none.
pub fn supports_fallbacks(model: &str) -> bool {
    ["claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"].iter().any(|family| model.starts_with(family))
}

pub fn cost_usd(profile: &Profile, model: &str, tokens_in: Option<i32>, tokens_out: Option<i32>) -> Option<f64> {
    let (_, input, output) = PRICES.iter().find(|(name, _, _)| *name == model)?;
    let factor = if profile.fast { 2.0 } else { 1.0 }; // fast mode is billed at twice the standard rate
    let usd = factor * (f64::from(tokens_in?) * input + f64::from(tokens_out?) * output) / 1e6;
    Some((usd * 1e6).round() / 1e6)
}

/// The body of POST /v1/messages. Pure, so the tests can check its shape: it is the request the
/// Python relay's SDK sends, field for field.
pub fn claude_body(cfg: &Config, images: &[Bytes], profile: &Profile, note: Option<&str>, subject: Option<&str>) -> Value {
    let mut content = Vec::new();
    for (page, jpeg) in images.iter().enumerate() {
        if images.len() > 1 {
            content.push(json!({"type": "text", "text": format!("Page {}", page + 1)}));
        }
        let data = base64::engine::general_purpose::STANDARD.encode(jpeg);
        content.push(json!({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": data}}));
    }
    content.push(json!({"type": "text", "text": note.filter(|note| !note.is_empty()).unwrap_or("Answer the question(s) in the photo.")}));

    // No temperature/top_p/top_k, no prefill, no budget_tokens: current models reject them.
    let effort = match profile.effort.as_deref() {
        None | Some("off") => "low",
        Some(effort) => effort,
    };
    let mut output_config = json!({"effort": effort});
    if cfg.structured == "schema" {
        output_config["format"] = json!({"type": "json_schema", "schema": cfg.answer_schema});
    }
    let mut body = json!({
        "model": profile.model,
        "max_tokens": MAX_TOKENS,
        "stream": true,
        "system": system_prompt(cfg, subject),
        "messages": [{"role": "user", "content": content}],
        "output_config": output_config,
    });
    if profile.effort.as_deref() == Some("off") {
        body["thinking"] = json!({"type": "disabled"}); // accepted by Haiku 5.5; Opus 5.5 rejects it
    }
    if profile.fast {
        body["speed"] = json!("fast");
    }
    if supports_fallbacks(&profile.model) {
        body["fallbacks"] = json!("default"); // on a policy decline the API re-runs on a fallback model
    }
    body
}

// ------------------------------------------------------------------------------------ claude

/// What a Messages API stream has said so far. It is fed one `data:` payload at a time, so the
/// tests replay whole streams without a network.
#[derive(Default)]
struct Reply {
    text: String,
    sent: bool,
    model: Option<String>,
    stop: Option<String>,
    input_tokens: Option<i32>,
    output_tokens: Option<i32>,
    failure: Option<String>,
}

fn tokens(count: &Value) -> Option<i32> {
    count.as_i64().and_then(|count| i32::try_from(count).ok())
}

fn clip(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

impl Reply {
    /// One event of the stream. Returns the answers, once: the moment their array is complete.
    fn feed(&mut self, payload: &str) -> Option<Vec<Value>> {
        let event: Value = serde_json::from_str(payload).ok()?;
        match event["type"].as_str()? {
            "message_start" => {
                self.model = event["message"]["model"].as_str().map(str::to_string);
                self.input_tokens = tokens(&event["message"]["usage"]["input_tokens"]);
            }
            // The model asked for declined and another one took over: that one served the reply.
            "content_block_start" if event["content_block"]["type"] == "fallback" => {
                if let Some(model) = event["content_block"]["to"]["model"].as_str() {
                    self.model = Some(model.to_string());
                }
            }
            // Only text: thinking and signature deltas are never read, kept or stored.
            "content_block_delta" if event["delta"]["type"] == "text_delta" => {
                self.text.push_str(event["delta"]["text"].as_str().unwrap_or(""));
                if !self.sent {
                    if let Some(answers) = scan_answers(&self.text) {
                        self.sent = true;
                        return Some(answers);
                    }
                }
            }
            "message_delta" => {
                if let Some(stop) = event["delta"]["stop_reason"].as_str() {
                    self.stop = Some(stop.to_string());
                }
                // ponytail: the usage of the attempt that served. After a mid-stream fallback the
                // declined attempt is in usage.iterations: read it if costs must be exact.
                self.input_tokens = tokens(&event["usage"]["input_tokens"]).or(self.input_tokens);
                self.output_tokens = tokens(&event["usage"]["output_tokens"]).or(self.output_tokens);
            }
            "error" => {
                let kind = event["error"]["type"].as_str().unwrap_or("error");
                self.failure = Some(clip(&format!("provider error ({kind}): {}", event["error"]["message"].as_str().unwrap_or("")), 300));
            }
            _ => {}
        }
        None
    }

    /// The stop reason is read before the content: a refusal or a cut reply is never parsed.
    fn finish(self, profile: &Profile) -> Final {
        let model = self.model.unwrap_or_else(|| profile.model.clone());
        let cost = cost_usd(profile, &model, self.input_tokens, self.output_tokens);
        let mut fin = Final { status: "ok", model, data: None, input_tokens: self.input_tokens, output_tokens: self.output_tokens, cost_usd: cost, error: None };
        let outcome = match (self.failure, self.stop.as_deref()) {
            (Some(failure), _) => Err(("error", failure)),
            (None, Some("refusal")) => Err(("refused", "the model declined this request".to_string())),
            (None, Some("max_tokens")) => Err(("error", "reply truncated (max_tokens)".to_string())),
            (None, None) => Err(("error", "the provider's stream ended without a stop reason".to_string())),
            (None, Some(_)) => parse_reply(&self.text).map_err(|problem| ("error", format!("unparseable reply ({problem}): {}", clip(&self.text, 300)))),
        };
        match outcome {
            Ok(data) => fin.data = Some(data),
            Err((status, error)) => (fin.status, fin.error) = (status, Some(error)),
        }
        fin
    }
}

fn claude_call(app: &App, method: reqwest::Method, path: &str) -> reqwest::RequestBuilder {
    app.http
        .request(method, format!("{}{path}", app.cfg.anthropic_url))
        .header("x-api-key", app.cfg.anthropic_key.as_deref().unwrap_or(""))
        .header("anthropic-version", API_VERSION)
}

/// One streaming request, one single turn: no earlier question, no thinking replayed.
async fn claude(app: &App, request: &Request, tx: &mpsc::Sender<Event>) -> Final {
    let model = request.profile.model.as_str();
    let failed = |status, error: &str| Final::failed(status, model, error.to_string());
    let body = claude_body(&app.cfg, &request.images, &request.profile, request.note.as_deref(), request.subject.as_deref());
    let mut call = claude_call(app, reqwest::Method::POST, "/v1/messages").header("content-type", "application/json").body(body.to_string());
    if supports_fallbacks(model) {
        call = call.header("anthropic-beta", FALLBACK_BETA);
    }
    // ponytail: one attempt. The Python relay's SDK retries once on 429 and 5xx: add that here
    // if llm_calls ever shows the provider failing often enough to matter inside a deadline.
    let response = match call.send().await {
        Ok(response) => response,
        Err(problem) if problem.is_timeout() => return failed("timeout", "provider timeout"),
        Err(_) => return failed("error", "cannot reach the provider"),
    };
    // Errors by status, never by matching text: the message is kept for whoever reads llm_calls.
    let status = response.status();
    if status == reqwest::StatusCode::TOO_MANY_REQUESTS {
        return failed("error", "rate limited (429)");
    }
    if !status.is_success() {
        let text = response.text().await.unwrap_or_default();
        let message = serde_json::from_str::<Value>(&text).ok().and_then(|body| body["error"]["message"].as_str().map(str::to_string));
        return failed("error", &clip(&format!("provider error {}: {}", status.as_u16(), message.unwrap_or(text)), 300));
    }
    let (mut reply, mut unread, mut chunks) = (Reply::default(), Vec::new(), response.bytes_stream());
    while let Some(chunk) = chunks.next().await {
        let Ok(chunk) = chunk else { return failed("error", "the provider's stream broke") };
        unread.extend_from_slice(&chunk);
        while let Some(end) = memchr(b'\n', &unread) {
            let line: Vec<u8> = unread.drain(..=end).collect();
            let Some(payload) = std::str::from_utf8(&line).ok().and_then(|line| line.strip_prefix("data:")) else { continue };
            if let Some(answers) = reply.feed(payload.trim()) {
                let _ = tx.send(Event::Answers(answers)).await;
            }
        }
    }
    reply.finish(&request.profile)
}

/// Open or refresh the connection to the provider, so an ask rarely pays a TLS handshake.
/// Listing one model is free. At most one attempt every 20 s. A failure here is not reported:
/// the real call reports real errors.
pub async fn warm(app: Shared) {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    if !app.cfg.warm || app.cfg.provider != "anthropic" {
        return;
    }
    {
        let mut last = LAST.lock().unwrap();
        if last.is_some_and(|at| at.elapsed() < Duration::from_secs(20)) {
            return;
        }
        *last = Some(Instant::now());
    }
    let _ = claude_call(&app, reqwest::Method::GET, "/v1/models?limit=1").send().await;
}

// -------------------------------------------------------------------------------------- fake

/// A note such as "fake:ttfa=0.4,review=0.1" slows the fake model for one ask: it is how a
/// black-box test gets a slow model. Same rule as fake_delays() in the Python relay.
pub fn fake_delays(note: Option<&str>, mut ttfa: f64, mut review: f64) -> (f64, f64) {
    if let Some(directive) = note.and_then(|n| n.strip_prefix("fake:")) {
        for part in directive.split(',') {
            let (name, value) = part.split_once('=').unwrap_or((part, ""));
            match (name.trim(), value.trim().parse::<f64>()) {
                ("ttfa", Ok(seconds)) => ttfa = seconds,
                ("review", Ok(seconds)) => review = seconds,
                _ => {}
            }
        }
    }
    (ttfa, review)
}

fn fake_bank() -> &'static Vec<Value> {
    static BANK: OnceLock<Vec<Value>> = OnceLock::new();
    BANK.get_or_init(|| {
        // ponytail: a copy of _FAKE_BANK in relay/app/llm.py. Move both to shared/ if a third copy appears.
        vec![
            json!({"answer": "B", "review": {"kind": "mcq", "lang": "fr", "question_text": "Quelle est la capitale de l'Australie ?",
                "choices": [
                    {"label": "A", "text": "Sydney", "key_error": "plus grande ville, pas la capitale"},
                    {"label": "B", "text": "Canberra", "key_error": ""},
                    {"label": "C", "text": "Melbourne", "key_error": "ancienne capitale provisoire"},
                    {"label": "D", "text": "Perth", "key_error": "capitale d'un État, pas du pays"}],
                "answer_text": "Canberra", "accepted": [],
                "explanation": "Canberra est la capitale fédérale de l'Australie depuis 1913."}}),
            json!({"answer": "Au", "review": {"kind": "blank", "lang": "en", "question_text": "The chemical symbol for gold is ___.",
                "choices": [], "answer_text": "Au", "accepted": ["AU"], "explanation": "Au comes from the Latin word aurum."}}),
            json!({"answer": "C", "review": {"kind": "mcq", "lang": "en", "question_text": "Which number comes next: 2, 6, 12, 20, ...?",
                "choices": [
                    {"label": "A", "text": "24", "key_error": "adds 4 again instead of 10"},
                    {"label": "B", "text": "28", "key_error": "adds 8, repeating the last step"},
                    {"label": "C", "text": "30", "key_error": ""},
                    {"label": "D", "text": "32", "key_error": "adds 12, skipping a step"}],
                "answer_text": "30", "accepted": [],
                "explanation": "The differences are 4, 6, 8, so the next is 10: 20 + 10 = 30."}}),
            json!({"answer": "Molière", "review": {"kind": "blank", "lang": "fr", "question_text": "« Le Malade imaginaire » a été écrit par ___.",
                "choices": [], "answer_text": "Molière", "accepted": ["Moliere", "Jean-Baptiste Poquelin"],
                "explanation": "Molière a écrit cette comédie-ballet en 1673."}}),
        ]
    })
}

async fn fake(cfg: &Config, request: &Request, tx: &mpsc::Sender<Event>) -> Final {
    static COUNTER: AtomicUsize = AtomicUsize::new(0);
    let bank = fake_bank();
    let picks: Vec<&Value> = request.images.iter().map(|_| &bank[COUNTER.fetch_add(1, Ordering::Relaxed) % bank.len()]).collect();
    let (ttfa, review) = fake_delays(request.note.as_deref(), cfg.fake_ttfa, cfg.fake_review);
    tokio::time::sleep(Duration::from_secs_f64(ttfa.max(0.0))).await;
    let answers: Vec<Value> = picks.iter().map(|pick| json!({"answer": pick["answer"], "confidence": 0.9})).collect();
    let _ = tx.send(Event::Answers(answers.clone())).await;
    tokio::time::sleep(Duration::from_secs_f64(review.max(0.0))).await;
    let reviews: Vec<Value> = picks.iter().map(|pick| pick["review"].clone()).collect();
    let data = json!({"answers": answers, "reviews": reviews, "issues": []});
    Final { status: "ok", model: "fake".into(), data: Some(data), input_tokens: Some(0), output_tokens: Some(0), cost_usd: Some(0.0), error: None }
}

// ---------------------------------------------------------------------------------- dispatch

/// Send the answers as early as possible, then the final result. Never panics, never logs content.
/// Only `fake` and `anthropic` get here: asks for the other providers go to the Python relay.
pub async fn stream_answer(app: Shared, request: Request, tx: mpsc::Sender<Event>) {
    let fin = match app.cfg.provider.as_str() {
        "anthropic" => claude(&app, &request, &tx).await,
        _ => fake(&app.cfg, &request, &tx).await,
    };
    let _ = tx.send(Event::Final(fin)).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The relay's configuration, with the settings a developer's .env could change pinned.
    fn config() -> Config {
        Config { structured: "schema".into(), reply_language: None, ..Config::load() }
    }

    fn profile(text: &str) -> Profile {
        crate::config::parse_profile(text)
    }

    fn jpeg() -> Bytes {
        Bytes::from_static(b"\xff\xd8\xff\xe0 a photo")
    }

    // The same file as test_scanner_cases_shared_with_the_rust_relay in relay/tests/test_api.py.
    #[test]
    fn scanner_agrees_with_the_python_relay_on_the_shared_cases() {
        let cfg = config();
        let cases: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(cfg.root.join("shared/scanner_cases.json")).unwrap()).unwrap();
        assert!(cases.len() >= 16);
        for case in &cases {
            let (name, text) = (case["name"].as_str().unwrap(), case["text"].as_str().unwrap());
            let expected = case["answers"].as_array().cloned();
            assert_eq!(scan_answers(text), expected, "{name}");
            // On the way there: nothing yet, or the final answers. Never a part of them.
            for (cut, _) in text.char_indices() {
                let early = scan_answers(&text[..cut]);
                assert!(early.is_none() || early == expected, "{name}, cut at byte {cut}");
            }
        }
    }

    #[test]
    fn reply_is_parsed_through_fences_and_prose() {
        assert_eq!(parse_reply("```json\n{\"answers\": []}\n```").unwrap(), json!({"answers": []}));
        assert_eq!(parse_reply("Here it is: {\"a\": {\"b\": 1}} done").unwrap()["a"]["b"], 1);
        assert!(parse_reply("no object here").is_err() && parse_reply("} {").is_err() && parse_reply("{\"cut\": ").is_err());
    }

    // Mirrors test_profiles_and_anthropic_request_shape (Python) and claudeRequestFollowsTheApiRules (Swift).
    #[test]
    fn claude_request_follows_the_api_rules() {
        let cfg = config();
        let haiku = claude_body(&cfg, &[jpeg()], &profile("claude-haiku-5-5@off"), None, None);
        assert_eq!(haiku["thinking"], json!({"type": "disabled"}));
        assert_eq!(haiku["output_config"]["effort"], "low"); // effort is always sent
        assert!(haiku.get("fallbacks").is_none() && !supports_fallbacks("claude-haiku-5-5")); // Haiku 5.5 has no server-side fallback
        let blocks = haiku["messages"][0]["content"].as_array().unwrap();
        assert_eq!(blocks.iter().map(|b| b["type"].as_str().unwrap()).collect::<Vec<_>>(), ["image", "text"]);
        assert_eq!(blocks[0]["source"], json!({"type": "base64", "media_type": "image/jpeg", "data": "/9j/4CBhIHBob3Rv"}));
        assert_eq!(blocks[1]["text"], "Answer the question(s) in the photo.");

        let opus = claude_body(&cfg, &[jpeg(), jpeg()], &profile("claude-opus-5-5@medium+fast"), Some("note"), Some("histoire"));
        assert_eq!(opus["fallbacks"], "default");
        assert!(supports_fallbacks("claude-opus-5-5") && supports_fallbacks("claude-fable-5-2") && !supports_fallbacks("claude-opus-4-8"));
        assert_eq!(opus["speed"], "fast");
        assert!(opus.get("thinking").is_none()); // Opus 5.5 rejects disabled thinking: the effort is lowered instead
        assert_eq!(opus["output_config"]["effort"], "medium");
        assert_eq!(opus["output_config"]["format"], json!({"type": "json_schema", "schema": cfg.answer_schema}));
        assert_eq!((&opus["model"], &opus["max_tokens"], &opus["stream"]), (&json!("claude-opus-5-5"), &json!(16000), &json!(true)));
        let keys: Vec<&str> = opus.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(keys, ["model", "max_tokens", "stream", "system", "messages", "output_config", "speed", "fallbacks"]);
        for banned in ["temperature", "top_p", "top_k", "budget_tokens"] {
            assert!(!opus.to_string().contains(banned), "{banned}");
        }
        let blocks = opus["messages"][0]["content"].as_array().unwrap();
        assert_eq!(blocks.iter().map(|b| b["type"].as_str().unwrap()).collect::<Vec<_>>(), ["text", "image", "text", "image", "text"]);
        assert_eq!((&blocks[0]["text"], &blocks[2]["text"], &blocks[4]["text"]), (&json!("Page 1"), &json!("Page 2"), &json!("note")));
        let messages = opus["messages"].as_array().unwrap();
        assert!(messages.len() == 1 && messages[0]["role"] == "user"); // one single turn, no prefill
        let system = opus["system"].as_str().unwrap();
        assert!(system.starts_with(&cfg.system_prompt) && system.ends_with("Subject: histoire.") && system.contains("\"answers\""));

        // The schema goes out in the order it is written in shared/: "answers" before "reviews".
        let sent = opus["output_config"]["format"]["schema"].to_string();
        let on_disk: String = std::fs::read_to_string(cfg.root.join("shared/answer_schema.json")).unwrap().split_whitespace().collect();
        assert_eq!(sent.split_whitespace().collect::<String>(), on_disk);
        assert!(sent.find("\"answers\"").unwrap() < sent.find("\"reviews\"").unwrap());

        // Without structured outputs the schema travels in the prompt, and the reply language too.
        let plain = Config { structured: "prompt".into(), reply_language: Some("French".into()), ..config() };
        let body = claude_body(&plain, &[jpeg()], &profile("claude-opus-5-5"), Some(""), None);
        assert!(body["output_config"].get("format").is_none() && body["output_config"]["effort"] == "low");
        let system = body["system"].as_str().unwrap();
        assert!(system.contains("Answer in French.") && system.contains("The JSON must match this schema exactly:\n{"));
        assert_eq!(body["messages"][0]["content"][1]["text"], "Answer the question(s) in the photo."); // an empty note is no note
    }

    fn replay(events: &[Value], profile: &Profile) -> (Vec<Vec<Value>>, Final) {
        let mut reply = Reply::default();
        let answers = events.iter().filter_map(|event| reply.feed(&event.to_string())).collect();
        (answers, reply.finish(profile))
    }

    fn text(delta: &str) -> Value {
        json!({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": delta}})
    }

    fn start(model: &str) -> Value {
        json!({"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "content": [], "stop_reason": null, "usage": {"input_tokens": 1200, "output_tokens": 1}}})
    }

    fn stop(reason: &str, output_tokens: u32) -> Value {
        json!({"type": "message_delta", "delta": {"stop_reason": reason, "stop_sequence": null}, "usage": {"output_tokens": output_tokens}})
    }

    const REPLY: &str = r#"{"answers": [{"answer": "B", "confidence": 0.9}], "reviews": [{"kind": "mcq", "question_text": "Capitale ?"}], "issues": []}"#;

    #[test]
    fn stream_gives_the_answers_first_then_the_reply_usage_and_cost() {
        let opus = profile("claude-opus-5-5@low");
        let mut events = vec![
            start("claude-opus-5-5"),
            json!({"type": "ping"}),
            json!({"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}),
            json!({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "{\"answers\": [\"not the reply\"]}"}}),
            json!({"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "c2ln"}}),
            json!({"type": "content_block_stop", "index": 0}),
            json!({"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}),
        ];
        // The reply arrives in pieces of seven bytes: the answers come out exactly once.
        events.extend(REPLY.as_bytes().chunks(7).map(|piece| text(std::str::from_utf8(piece).unwrap())));
        events.extend([json!({"type": "content_block_stop", "index": 1}), stop("end_turn", 300), json!({"type": "message_stop"})]);
        let (answers, fin) = replay(&events, &opus);
        assert_eq!(answers, vec![vec![json!({"answer": "B", "confidence": 0.9})]]); // thinking text is never scanned
        assert_eq!((fin.status, fin.model.as_str(), fin.error), ("ok", "claude-opus-5-5", None));
        assert_eq!(fin.data.unwrap()["reviews"][0]["question_text"], "Capitale ?");
        assert_eq!((fin.input_tokens, fin.output_tokens), (Some(1200), Some(300)));
        assert_eq!(fin.cost_usd, Some(0.0108)); // (1200 x $4 + 300 x $20) per million

        // Before the answers array closes, nothing goes out.
        let cut = REPLY.find(']').unwrap();
        assert!(replay(&[start("claude-opus-5-5"), text(&REPLY[..cut])], &opus).0.is_empty());
        // Fast mode costs twice as much. An unknown model has no price.
        let (_, fast) = replay(&[start("claude-opus-5-5"), text(REPLY), stop("end_turn", 300)], &profile("claude-opus-5-5@low+fast"));
        assert_eq!(fast.cost_usd, Some(0.0216));
        assert_eq!(replay(&[start("claude-next"), text(REPLY), stop("end_turn", 300)], &opus).1.cost_usd, None);
    }

    #[test]
    fn stop_reason_is_read_before_the_content() {
        let opus = profile("claude-opus-5-5@low");
        // A refusal, even after some output: refused, and the partial reply is not parsed.
        let (answers, fin) = replay(&[start("claude-opus-5-5"), text(REPLY), stop("refusal", 40)], &opus);
        assert_eq!((fin.status, fin.error.as_deref()), ("refused", Some("the model declined this request")));
        assert!(fin.data.is_none() && answers.len() == 1);
        let (_, fin) = replay(&[start("claude-opus-5-5"), stop("refusal", 0)], &opus);
        assert_eq!(fin.status, "refused");
        // A reply cut by max_tokens is an error, not a shorter reply.
        let (_, fin) = replay(&[start("claude-opus-5-5"), text(REPLY), stop("max_tokens", 16000)], &opus);
        assert_eq!((fin.status, fin.error.as_deref()), ("error", Some("reply truncated (max_tokens)")));
        assert!(fin.data.is_none());
        // No stop reason at all: the stream was cut.
        let (_, fin) = replay(&[start("claude-opus-5-5"), text(REPLY)], &opus);
        assert_eq!((fin.status, fin.data.is_none()), ("error", true));
        // An error event in the stream: reported by its type.
        let overloaded = json!({"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}});
        let (_, fin) = replay(&[start("claude-opus-5-5"), text(REPLY), overloaded], &opus);
        assert_eq!((fin.status, fin.error.as_deref()), ("error", Some("provider error (overloaded_error): Overloaded")));
        // A reply that is not JSON keeps its first 300 characters: the only case where a reply is stored.
        let (_, fin) = replay(&[start("claude-opus-5-5"), text(&"é".repeat(400)), stop("end_turn", 9)], &opus);
        assert_eq!(fin.status, "error");
        let kept = fin.error.unwrap();
        assert!(kept.starts_with("unparseable reply (no JSON object in the reply): ") && kept.ends_with(&"é".repeat(300)) && !kept.ends_with(&"é".repeat(301)));
    }

    #[test]
    fn the_model_that_served_is_stored_after_a_fallback() {
        let opus = profile("claude-opus-5-5@low");
        // Sticky routing: the stream already opens on the fallback model.
        let (_, fin) = replay(&[start("claude-opus-4-8"), text(REPLY), stop("end_turn", 300)], &opus);
        assert_eq!((fin.status, fin.model.as_str()), ("ok", "claude-opus-4-8"));
        assert_eq!(fin.cost_usd, Some(0.0135)); // at the price of the model that served
        // A decline in mid-stream: a fallback block marks the switch, and the text goes on.
        let (half, rest) = REPLY.split_at(60);
        let switch = json!({"type": "content_block_start", "index": 1, "content_block": {"type": "fallback", "from": {"model": "claude-opus-5-5"}, "to": {"model": "claude-opus-4-8"}}});
        let (answers, fin) = replay(&[start("claude-opus-5-5"), text(half), switch, text(rest), stop("end_turn", 300)], &opus);
        assert_eq!((fin.status, fin.model.as_str(), answers.len()), ("ok", "claude-opus-4-8", 1));
        assert_eq!(fin.data.unwrap()["issues"], json!([]));
    }

    #[test]
    fn fake_delays_follow_the_note_like_the_python_relay() {
        assert_eq!(fake_delays(None, 0.06, 0.06), (0.06, 0.06));
        assert_eq!(fake_delays(Some("fake:ttfa=0.4,review=0.1"), 0.06, 0.06), (0.4, 0.1));
        assert_eq!(fake_delays(Some("fake:ttfa=2"), 0.06, 0.06), (2.0, 0.06));
        assert_eq!(fake_delays(Some("fake:ttfa=soon"), 0.06, 0.06), (0.06, 0.06));
        assert_eq!(fake_delays(Some("a real note, fake:ttfa=9"), 0.06, 0.06), (0.06, 0.06));
    }
}
