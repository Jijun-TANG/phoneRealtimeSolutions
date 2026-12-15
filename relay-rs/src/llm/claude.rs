//! Claude over the Messages API: the request, the stream it answers with, and what it cost.
//! There is no official SDK for Rust. The request is the one the Python relay's SDK sends.

use axum::body::Bytes;
use base64::Engine;
use futures_util::StreamExt;
use memchr::memchr;
use serde_json::{json, Value};
use tokio::sync::mpsc;

use super::{
    reply::{parse_reply, scan_answers},
    Event, Final, Request,
};
use crate::{
    app::App,
    config::{Config, Profile},
};

const MAX_TOKENS: u32 = 16000; // a backstop: thinking counts toward it, so never lowball
const API_VERSION: &str = "2026-10-21"; // the version the Python relay's SDK sends: move them together
const FALLBACK_BETA: &str = "server-side-fallback-2026-07-01";

/** USD per million tokens (input, output). Used for llm_calls.cost_usd. */
// ponytail: a copy of PRICES in relay-py/app/llm/pricing.py. Move both to shared/ if a third copy appears.
const PRICES: [(&str, f64, f64); 6] = [
    ("claude-opus-5-5", 4.0, 20.0),
    ("claude-sonnet-5-5", 2.0, 10.0),
    ("claude-haiku-5-5", 0.10, 0.50),
    ("claude-fable-5-2", 8.0, 40.0),
    ("claude-opus-5", 5.0, 25.0),
    ("claude-opus-4-8", 5.0, 25.0),
];

/**
 * Builds the system prompt: the text of `shared/`, then one line for each thing this ask or relay adds.
 *
 * `claude_body` calls it for each ask. The shared text has been in memory since `Config.load` read it, so no file is
 * opened while a phone waits. The subject has come a longer way: the app gave it to `create_session`, `decide` found it
 * in memory, and `run_ask` put it into the request. The Python relay adds the same lines in the same order, in
 * `prompt.py`.
 *
 * Args:
 * - `cfg` (`&Config`): the prompt, the reply language, and the schema when LLM_STRUCTURED=prompt puts it here.
 * - `subject` (`Option<&str>`): the subject of the session. Empty is none.
 *
 * Returns:
 * `String`: the prompt as it is sent.
 */
fn system_prompt(cfg: &Config, subject: Option<&str>) -> String {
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

/**
 * Says whether the API can hand a refused request to another model.
 *
 * These server-side refusal fallbacks exist on these Claude models. Haiku 5.5 has none.
 *
 * Two places must agree about one request: `claude_body` writes `fallbacks` into the body, and `stream` adds the beta
 * header that goes with it. If another model does take over, `Reply.feed` sees its name in the stream, and that name is
 * the one that is stored and sent in `done`. The Python relay keeps the same list of models in a function of the same
 * name.
 *
 * Args:
 * - `model` (`&str`): the exact model id.
 *
 * Returns:
 * `bool`: true for a model whose request carries `fallbacks` and the beta header.
 */
fn supports_fallbacks(model: &str) -> bool {
    ["claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"]
        .iter()
        .any(|family| model.starts_with(family))
}

/**
 * Prices a call with the table above.
 *
 * `Reply.finish` calls it for every stream that has ended, even when the reply turns out to be useless. The amount
 * travels in the `Final` to `run_ask`, and `finish_ask` writes it into `llm_calls`. When a session ends, the amounts of
 * its asks are added up for the summary of `end_session`. The prices stand a second time in `pricing.py`, for the asks
 * that the Python relay answers itself.
 *
 * Args:
 * - `profile` (`&Profile`): only for its fast mode.
 * - `model` (`&str`): the model that served, which a fallback may have changed.
 * - `tokens_in` (`Option<i32>`): input tokens.
 * - `tokens_out` (`Option<i32>`): output tokens, thinking included.
 *
 * Returns:
 * `Option<f64>`: US dollars, to the millionth. `None` when the price or a count is not known.
 */
fn cost_usd(profile: &Profile, model: &str, tokens_in: Option<i32>, tokens_out: Option<i32>) -> Option<f64> {
    let (_, input, output) = PRICES.iter().find(|(name, _, _)| *name == model)?;
    let factor = if profile.fast { 2.0 } else { 1.0 }; // fast mode is billed at twice the standard rate
    let usd = factor * (f64::from(tokens_in?) * input + f64::from(tokens_out?) * output) / 1e6;
    Some((usd * 1e6).round() / 1e6)
}

/**
 * Builds the body of POST /v1/messages. Pure, so the tests can check its shape.
 *
 * It is the request the Python relay's SDK sends, field for field: change `anthropic_request` in
 * relay-py/app/llm/claude.py with it. With LLM_STRUCTURED=prompt only the spacing of the schema differs.
 *
 * `stream` begins with it and sends what it returns, unchanged. The photos become base64 here, letters that JSON can
 * carry. By then the phone has its `accepted` and `pre_model_us` has been measured, so this time counts as the model's
 * and not as the relay's. `test_the_rust_relay_sends_what_the_official_sdk_sends` runs both relays against a stand-in
 * for Claude and compares the two requests.
 *
 * Args:
 * - `cfg` (`&Config`): the prompt, the schema, and how the schema is sent.
 * - `images` (`&[Bytes]`): the JPEGs. Two or more are announced as Page 1, Page 2…
 * - `profile` (`&Profile`): the model, the effort and the fast mode.
 * - `note` (`Option<&str>`): the user's instruction. Without one, a fixed sentence asks for the answers.
 * - `subject` (`Option<&str>`): the subject of the session.
 *
 * Returns:
 * `Value`: the JSON, its keys in the order they are sent.
 */
fn claude_body(cfg: &Config, images: &[Bytes], profile: &Profile, note: Option<&str>, subject: Option<&str>) -> Value {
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

/**
 * What a Messages API stream has said so far. It is fed one `data:` payload at a time, so the
 * tests replay whole streams without a network.
 */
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

/**
 * Reads a token count of the stream.
 *
 * `Reply.feed` reads the counts with it, when a message opens and again when it ends. If a count is missing at the end,
 * `feed` keeps the one it had. If none ever came, `cost_usd` gives no price, which is better than a wrong one.
 *
 * Args:
 * - `count` (`&Value`): a field of `usage`, null when the event has none.
 *
 * Returns:
 * `Option<i32>`: `None` for anything that is not a count.
 */
fn tokens(count: &Value) -> Option<i32> {
    count.as_i64().and_then(|count| i32::try_from(count).ok())
}

/**
 * Keeps the start of a text. It counts characters, not bytes: an accent is never cut in two.
 *
 * What is shortened here ends in the column `error` of `llm_calls` and, through `outcome`, in the message that the user
 * reads. `feed` uses it for an error in the middle of a stream, `finish` for a reply that is no JSON, and `stream` for
 * a request that the provider has turned down. How long such a text is, the provider or the model decides, so the limit
 * has to be set here.
 *
 * Args:
 * - `text` (`&str`): an error message, or a reply that cannot be read.
 * - `max` (`usize`): how many characters.
 *
 * Returns:
 * `String`: the text itself when it is shorter.
 */
fn clip(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

impl Reply {
    /**
     * Takes in one event of the stream. What cannot be read, or has a type not known here, is skipped.
     *
     * `stream` calls it for each `data:` line as it comes off the network, one after the other, within a single task.
     * The text grows with every call, and `scan_answers` looks at it until the answers are complete. `stream` then
     * sends them to `run_ask`, while the model is still writing the reviews. The name of the model, the stop reason,
     * the counts and an error are only remembered here: `Reply.finish` judges them at the end.
     *
     * Args:
     * - `payload` (`&str`): the JSON of its `data:` line.
     *
     * Returns:
     * `Option<Vec<Value>>`: the answers, once: the moment their array is complete.
     */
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
                self.failure = Some(clip(
                    &format!("provider error ({kind}): {}", event["error"]["message"].as_str().unwrap_or("")),
                    300,
                ));
            }
            _ => {}
        }
        None
    }

    /**
     * Closes the stream and judges it.
     *
     * The stop reason is read before the content: a refusal or a cut reply is never parsed. Only a reply
     * that cannot be parsed leaves its first 300 characters in the error.
     *
     * When the provider's reply has ended, `stream` calls it after the last `feed`. It uses the `Reply` up, so nothing
     * can be added afterwards. The `Final` goes back through `stream_answer` to `run_ask`, which makes the questions,
     * the status and the row in `llm_calls` out of it. Answers that `feed` has given out before stay on the phone, even
     * when the verdict here is an error.
     *
     * Args:
     * - `profile` (`&Profile`): the model asked for, when the stream named none, and the fast mode for the price.
     *
     * Returns:
     * `Final`: the parsed reply with its tokens and cost, or why there is none.
     */
    fn finish(self, profile: &Profile) -> Final {
        let model = self.model.unwrap_or_else(|| profile.model.clone());
        let cost = cost_usd(profile, &model, self.input_tokens, self.output_tokens);
        let mut fin = Final {
            status: "ok",
            model,
            data: None,
            input_tokens: self.input_tokens,
            output_tokens: self.output_tokens,
            cost_usd: cost,
            error: None,
        };
        let outcome = match (self.failure, self.stop.as_deref()) {
            (Some(failure), _) => Err(("error", failure)),
            (None, Some("refusal")) => Err(("refused", "the model declined this request".to_string())),
            (None, Some("max_tokens")) => Err(("error", "reply truncated (max_tokens)".to_string())),
            (None, None) => Err(("error", "the provider's stream ended without a stop reason".to_string())),
            (None, Some(_)) => parse_reply(&self.text)
                .map_err(|problem| ("error", format!("unparseable reply ({problem}): {}", clip(&self.text, 300)))),
        };
        match outcome {
            Ok(data) => fin.data = Some(data),
            Err((status, error)) => (fin.status, fin.error) = (status, Some(error)),
        }
        fin
    }
}

/**
 * A request to the provider with its two headers: the key and the version.
 *
 * Both kinds of call to Claude begin with it: the paid one of `stream`, and the free one with which `warm` keeps a
 * connection open. They use the one HTTP client of the relay, and that is the point, because the connection that `warm`
 * has opened is then still there when an ask comes. The key of the provider is put on a request here and nowhere else.
 *
 * Args:
 * - `app` (`&App`): the HTTP client, the address and the key.
 * - `method` (`reqwest::Method`): GET or POST.
 * - `path` (`&str`): the path after the host, query included.
 *
 * Returns:
 * `reqwest::RequestBuilder`: the request, not sent yet.
 */
pub(super) fn api_call(app: &App, method: reqwest::Method, path: &str) -> reqwest::RequestBuilder {
    app.http
        .request(method, format!("{}{path}", app.cfg.anthropic_url))
        .header("x-api-key", app.cfg.anthropic_key.as_deref().unwrap_or(""))
        .header("anthropic-version", API_VERSION)
}

/**
 * One streaming request, one single turn: no earlier question, no thinking replayed.
 *
 * `stream_answer` calls it when Claude is the provider, inside the task that `run_ask` has started for the model. It
 * sends what `claude_body` has built and reads the reply while it arrives. The network may cut that anywhere, so the
 * bytes are collected until a line is complete, and only then does `Reply.feed` see it. The answers go to `run_ask`
 * through the channel, a small queue between two tasks, while the rest is still coming. When the time is up `run_ask`
 * stops this task wherever it stands, and the connection is closed with it. In the Python relay the official SDK does
 * most of this, in `anthropic_stream`.
 *
 * Args:
 * - `app` (`&App`): the HTTP client and the configuration.
 * - `request` (`&Request`): the photos, the profile, the note and the subject.
 * - `tx` (`&mpsc::Sender<Event>`): where the answers go, the moment they are complete.
 *
 * Returns:
 * `Final`: the whole reply, or why there is none.
 */
pub(super) async fn stream(app: &App, request: &Request, tx: &mpsc::Sender<Event>) -> Final {
    let model = request.profile.model.as_str();
    let failed = |status, error: &str| Final::failed(status, model, error.to_string());
    let body =
        claude_body(&app.cfg, &request.images, &request.profile, request.note.as_deref(), request.subject.as_deref());
    let mut call = api_call(app, reqwest::Method::POST, "/v1/messages")
        .header("content-type", "application/json")
        .body(body.to_string());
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
        let message = serde_json::from_str::<Value>(&text)
            .ok()
            .and_then(|body| body["error"]["message"].as_str().map(str::to_string));
        return failed(
            "error",
            &clip(&format!("provider error {}: {}", status.as_u16(), message.unwrap_or(text)), 300),
        );
    }
    let (mut reply, mut unread, mut chunks) = (Reply::default(), Vec::new(), response.bytes_stream());
    while let Some(chunk) = chunks.next().await {
        let Ok(chunk) = chunk else { return failed("error", "the provider's stream broke") };
        unread.extend_from_slice(&chunk);
        while let Some(end) = memchr(b'\n', &unread) {
            let line: Vec<u8> = unread.drain(..=end).collect();
            let Some(payload) = std::str::from_utf8(&line).ok().and_then(|line| line.strip_prefix("data:")) else {
                continue;
            };
            if let Some(answers) = reply.feed(payload.trim()) {
                let _ = tx.send(Event::Answers(answers)).await;
            }
        }
    }
    reply.finish(&request.profile)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config;

    /**
     * The relay's configuration, with the settings a developer's .env could change pinned.
     *
     * `claude_request_follows_the_api_rules` needs it twice, once as it is and once with the schema moved into the
     * prompt. `Config.load` reads the real prompt and the real schema from `shared/`, so the test looks at what would
     * really be sent. The address and the key in these settings are never used, because nothing goes over the network.
     *
     * Returns:
     * `Config`: schema mode, no reply language.
     */
    fn config() -> Config {
        Config { structured: "schema".into(), reply_language: None, ..Config::load() }
    }

    /**
     * A profile in the spelling of `.env`.
     *
     * The tests of the request and those of the stream name their model with it, in the short form that an operator
     * writes in `.env`. It leads to `parse_profile`, which also reads the real settings at startup, so no test works
     * with a profile that the relay would understand differently.
     *
     * Args:
     * - `text` (`&str`): `model@effort+fast`.
     *
     * Returns:
     * `Profile`: the same, read.
     */
    fn profile(text: &str) -> Profile {
        config::parse_profile(text)
    }

    /**
     * A photo small enough to recognise in base64.
     *
     * `claude_request_follows_the_api_rules` puts one or two of them into a request. `claude_body` never opens a photo,
     * so a few bytes are enough to see how it is wrapped. The test then looks for exactly these bytes, in their base64
     * form.
     *
     * Returns:
     * `Bytes`: the first bytes of a JPEG, then text.
     */
    fn jpeg() -> Bytes {
        Bytes::from_static(b"\xff\xd8\xff\xe0 a photo")
    }

    /**
     * What the API rejects never goes out, and what it needs always does: one request per kind of profile.
     *
     * Mirrors `test_profiles_and_anthropic_request_shape` (Python) and `claudeRequestFollowsTheApiRules` (Swift).
     *
     * `config` and `jpeg` prepare the settings and the photos. `claude_body` then builds one request for Haiku, one for
     * Opus with two pages, a note and a subject, and one with the schema in the prompt, and nothing is sent. The checks
     * go through the rules in `CLAUDE.md`, including the fields that must never appear. Then the schema is compared
     * with the file in `shared/`: `answers` has to stay in front, because the model writes in that order. That the
     * request also equals the one of the official SDK is proved elsewhere, in `test_claude.py`.
     */
    #[test]
    fn claude_request_follows_the_api_rules() {
        let cfg = config();
        let haiku = claude_body(&cfg, &[jpeg()], &profile("claude-haiku-5-5@off"), None, None);
        assert_eq!(haiku["thinking"], json!({"type": "disabled"}));
        assert_eq!(haiku["output_config"]["effort"], "low"); // effort is always sent
        assert!(haiku.get("fallbacks").is_none() && !supports_fallbacks("claude-haiku-5-5")); // Haiku 5.5 has no server-side fallback
        let blocks = haiku["messages"][0]["content"].as_array().unwrap();
        assert_eq!(blocks.iter().map(|b| b["type"].as_str().unwrap()).collect::<Vec<_>>(), ["image", "text"]);
        assert_eq!(
            blocks[0]["source"],
            json!({"type": "base64", "media_type": "image/jpeg", "data": "/9j/4CBhIHBob3Rv"})
        );
        assert_eq!(blocks[1]["text"], "Answer the question(s) in the photo.");

        let opus = claude_body(
            &cfg,
            &[jpeg(), jpeg()],
            &profile("claude-opus-5-5@medium+fast"),
            Some("note"),
            Some("histoire"),
        );
        assert_eq!(opus["fallbacks"], "default");
        assert!(
            supports_fallbacks("claude-opus-5-5")
                && supports_fallbacks("claude-fable-5-2")
                && !supports_fallbacks("claude-opus-4-8")
        );
        assert_eq!(opus["speed"], "fast");
        assert!(opus.get("thinking").is_none()); // Opus 5.5 rejects disabled thinking: the effort is lowered instead
        assert_eq!(opus["output_config"]["effort"], "medium");
        assert_eq!(opus["output_config"]["format"], json!({"type": "json_schema", "schema": cfg.answer_schema}));
        assert_eq!(
            (&opus["model"], &opus["max_tokens"], &opus["stream"]),
            (&json!("claude-opus-5-5"), &json!(16000), &json!(true))
        );
        let keys: Vec<&str> = opus.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(
            keys,
            ["model", "max_tokens", "stream", "system", "messages", "output_config", "speed", "fallbacks"]
        );
        for banned in ["temperature", "top_p", "top_k", "budget_tokens"] {
            assert!(!opus.to_string().contains(banned), "{banned}");
        }
        let blocks = opus["messages"][0]["content"].as_array().unwrap();
        assert_eq!(
            blocks.iter().map(|b| b["type"].as_str().unwrap()).collect::<Vec<_>>(),
            ["text", "image", "text", "image", "text"]
        );
        assert_eq!(
            (&blocks[0]["text"], &blocks[2]["text"], &blocks[4]["text"]),
            (&json!("Page 1"), &json!("Page 2"), &json!("note"))
        );
        let messages = opus["messages"].as_array().unwrap();
        assert!(messages.len() == 1 && messages[0]["role"] == "user"); // one single turn, no prefill
        let system = opus["system"].as_str().unwrap();
        assert!(
            system.starts_with(&cfg.system_prompt)
                && system.ends_with("Subject: histoire.")
                && system.contains("\"answers\"")
        );

        // The schema goes out in the order it is written in shared/: "answers" before "reviews".
        let sent = opus["output_config"]["format"]["schema"].to_string();
        let on_disk: String = std::fs::read_to_string(config::root().join("shared/answer_schema.json"))
            .unwrap()
            .split_whitespace()
            .collect();
        assert_eq!(sent.split_whitespace().collect::<String>(), on_disk);
        assert!(sent.find("\"answers\"").unwrap() < sent.find("\"reviews\"").unwrap());

        // Without structured outputs the schema travels in the prompt, and the reply language too.
        let plain = Config { structured: "prompt".into(), reply_language: Some("French".into()), ..config() };
        let body = claude_body(&plain, &[jpeg()], &profile("claude-opus-5-5"), Some(""), None);
        assert!(body["output_config"].get("format").is_none() && body["output_config"]["effort"] == "low");
        let system = body["system"].as_str().unwrap();
        assert!(system.contains("Answer in French.") && system.contains("The JSON must match this schema exactly:\n{"));
        // An empty note is no note.
        assert_eq!(body["messages"][0]["content"][1]["text"], "Answer the question(s) in the photo.");
    }

    /**
     * Feeds a whole stream to a new `Reply`.
     *
     * Every test of the stream hands its list of events to it. They go through `Reply.feed` one by one and end in
     * `Reply.finish`, as they would in `stream`, only that no connection is involved. So a test sees both things that
     * matter to `run_ask`: how often answers came out, and what the last word was. The `replay` in `run.rs` is
     * something else, it sends a stored ask to a phone again.
     *
     * Args:
     * - `events` (`&[Value]`): the events, in order.
     * - `profile` (`&Profile`): what was asked for.
     *
     * Returns:
     * `(Vec<Vec<Value>>, Final)`: each time answers came out, and the last word.
     */
    fn replay(events: &[Value], profile: &Profile) -> (Vec<Vec<Value>>, Final) {
        let mut reply = Reply::default();
        let answers = events.iter().filter_map(|event| reply.feed(&event.to_string())).collect();
        (answers, reply.finish(profile))
    }

    /**
     * A piece of the reply.
     *
     * The tests of the stream build their replies with it, in one piece or in many, between `start` and `stop`. In
     * `Reply.feed` every piece is added to the text so far, and `scan_answers` looks at it again until the answers are
     * complete.
     *
     * Args:
     * - `delta` (`&str`): its text.
     *
     * Returns:
     * `Value`: a `content_block_delta` event.
     */
    fn text(delta: &str) -> Value {
        json!({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": delta}})
    }

    /**
     * The opening of a stream.
     *
     * Every list of events in these tests opens with it, and most go on with `text` and `stop`. `Reply.feed` takes the
     * name of the model and the input tokens from it. `cost_usd` needs both later, for the price.
     *
     * Args:
     * - `model` (`&str`): the model that serves.
     *
     * Returns:
     * `Value`: a `message_start` event, 1200 input tokens.
     */
    fn start(model: &str) -> Value {
        json!({"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "content": [], "stop_reason": null, "usage": {"input_tokens": 1200, "output_tokens": 1}}})
    }

    /**
     * The end of a message.
     *
     * It ends a list of events the way Claude ends a message. A list without it plays a stream that broke off, which
     * the tests need as well. `Reply.feed` keeps the reason and the count, and `Reply.finish` looks at the reason
     * before it looks at the text.
     *
     * Args:
     * - `reason` (`&str`): its stop reason.
     * - `output_tokens` (`u32`): the final count.
     *
     * Returns:
     * `Value`: a `message_delta` event.
     */
    fn stop(reason: &str, output_tokens: u32) -> Value {
        json!({"type": "message_delta", "delta": {"stop_reason": reason, "stop_sequence": null}, "usage": {"output_tokens": output_tokens}})
    }

    const REPLY: &str = r#"{"answers": [{"answer": "B", "confidence": 0.9}], "reviews": [{"kind": "mcq", "question_text": "Capitale ?"}], "issues": []}"#;

    /**
     * The answers leave once, the moment their array closes, and never out of the model's thinking.
     *
     * The test writes down a whole stream as Claude would send it: some thinking first, then the reply in pieces of a
     * few bytes. `replay` feeds it to a `Reply`, without any network. The first check proves that the answers come out
     * exactly once, and that a trap hidden in the thinking is not taken for them. Then the reply, the counts and the
     * price are compared. The shorter streams after that show that nothing leaves before the list of answers is closed,
     * and what fast mode and an unknown model mean for the price.
     */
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
        events.extend([
            json!({"type": "content_block_stop", "index": 1}),
            stop("end_turn", 300),
            json!({"type": "message_stop"}),
        ]);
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
        let (_, fast) = replay(
            &[start("claude-opus-5-5"), text(REPLY), stop("end_turn", 300)],
            &profile("claude-opus-5-5@low+fast"),
        );
        assert_eq!(fast.cost_usd, Some(0.0216));
        assert_eq!(replay(&[start("claude-next"), text(REPLY), stop("end_turn", 300)], &opus).1.cost_usd, None);
    }

    /**
     * A complete JSON reply is worth nothing after a refusal, a cut at max_tokens, an error or a broken stream.
     *
     * Each case is a short stream that `replay` plays, and most of them carry the same complete and correct reply. Only
     * the ending differs: a refusal, a cut at the token limit, no ending at all, an error. The status must follow the
     * ending every time, although the text could be read. The last case is a text that is no JSON, of which only the
     * beginning may be kept. It is made of accented letters, so a cut that counts bytes instead of letters would show.
     */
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
        assert_eq!(
            (fin.status, fin.error.as_deref()),
            ("error", Some("provider error (overloaded_error): Overloaded"))
        );
        // A reply that is not JSON keeps its first 300 characters: the only case where a reply is stored.
        let (_, fin) = replay(&[start("claude-opus-5-5"), text(&"é".repeat(400)), stop("end_turn", 9)], &opus);
        assert_eq!(fin.status, "error");
        let kept = fin.error.unwrap();
        assert!(
            kept.starts_with("unparseable reply (no JSON object in the reply): ")
                && kept.ends_with(&"é".repeat(300))
                && !kept.ends_with(&"é".repeat(301))
        );
    }

    /**
     * Name and price follow the fallback model, whether it opened the stream or took over in the middle.
     *
     * When the model asked for declines, Claude can hand the question to another one: that is a fallback. `replay`
     * plays both forms of it, a stream that opens under the other name, and one in which a `fallback` block stands in
     * the middle of the reply. In both the `Final` must carry the name of the model that wrote the reply, because
     * `run_ask` stores it and `cost_usd` takes the price from it. The answers still come out only once, although the
     * change cuts the text in two.
     */
    #[test]
    fn the_model_that_served_is_stored_after_a_fallback() {
        let opus = profile("claude-opus-5-5@low");
        // Sticky routing: the stream already opens on the fallback model.
        let (_, fin) = replay(&[start("claude-opus-4-8"), text(REPLY), stop("end_turn", 300)], &opus);
        assert_eq!((fin.status, fin.model.as_str()), ("ok", "claude-opus-4-8"));
        // At the price of the model that served.
        assert_eq!(fin.cost_usd, Some(0.0135));
        // A decline in mid-stream: a fallback block marks the switch, and the text goes on.
        let (half, rest) = REPLY.split_at(60);
        let switch = json!({"type": "content_block_start", "index": 1, "content_block": {"type": "fallback", "from": {"model": "claude-opus-5-5"}, "to": {"model": "claude-opus-4-8"}}});
        let (answers, fin) =
            replay(&[start("claude-opus-5-5"), text(half), switch, text(rest), stop("end_turn", 300)], &opus);
        assert_eq!((fin.status, fin.model.as_str(), answers.len()), ("ok", "claude-opus-4-8", 1));
        assert_eq!(fin.data.unwrap()["issues"], json!([]));
    }
}
