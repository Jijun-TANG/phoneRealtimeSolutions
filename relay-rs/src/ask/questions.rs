//! From the model's reply to the Question shape of the API. Pure, but for the new ids.

use serde_json::{json, Value};
use uuid::Uuid;

/**
 * Turns any JSON value into text: the model may send a number where the schema says string.
 *
 * Args:
 * - `value` (`&Value`): a field of the reply.
 *
 * Returns:
 * `String`: the string itself, an empty one for null, else the JSON.
 */
fn text(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Null => String::new(),
        other => other.to_string(),
    }
}

/**
 * Reads how sure the model is of one answer. A value that is missing or unreadable counts as 0.5.
 *
 * Args:
 * - `entry` (`&Value`): one item of `answers`, or null for an answer that came as a bare string.
 *
 * Returns:
 * `f64`: from 0 to 1. A number outside is brought to the nearest end.
 */
fn confidence(entry: &Value) -> f64 {
    let raw = match entry.get("confidence") {
        Some(Value::Number(n)) => n.as_f64(),
        Some(Value::String(s)) => s.parse().ok(),
        Some(_) => None,
        None => Some(0.5),
    };
    raw.filter(|c| c.is_finite()).map(|c| c.clamp(0.0, 1.0)).unwrap_or(0.5)
}

/**
 * Pairs `answers[i]` with `reviews[i]` into the Question shape of the API.
 *
 * The answers decide how many questions there are. A review that is missing leaves its fields empty.
 *
 * Args:
 * - `data` (`Option<&Value>`): the model's reply, `None` when there is no good one.
 *
 * Returns:
 * `(Vec<Value>, Vec<String>)`: the questions, each with a new id, and what the model said about the photo.
 */
pub(super) fn build_questions(data: Option<&Value>) -> (Vec<Value>, Vec<String>) {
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

/**
 * Builds the `answer` event: the answers alone, before any review is written.
 *
 * Args:
 * - `answers` (`&[Value]`): as the model gave them.
 * - `ttfa_ms` (`i32`): milliseconds from the start of the handler to the answers.
 * - `deadline` (`f64`): in seconds, from the same start.
 *
 * Returns:
 * `Value`: the answers numbered from 1, `ttfa_ms`, and `late` when the deadline had passed.
 */
pub(super) fn answer_event(answers: &[Value], ttfa_ms: i32, deadline: f64) -> Value {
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

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * A model that bends the schema still gives questions: a bare string, a confidence of 1.7, a number for a review.
     */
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
