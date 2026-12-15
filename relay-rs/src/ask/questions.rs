//! From the model's reply to the Question shape of the API. Pure, but for the new ids.

use serde_json::{json, Value};
use uuid::Uuid;

/**
 * Turns any JSON value into text: the model may send a number where the schema says string.
 *
 * `answer_event` uses it for the answers that the phone shows first, `build_questions` for every text of the review. A
 * field that the model has left out arrives as null and becomes an empty text, so one missing word never costs the
 * whole question. What comes out goes to the phone and, through `finish_ask`, into the table `questions`.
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
 * `answer_event` and `build_questions` both call it for the same answer, so the number in the quick event and the one
 * in the review agree. The table `questions` takes only values between 0 and 1. A single number outside would make
 * `finish_ask` fail, and nothing of the answer would be kept.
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
 * When the model call has ended, `run_ask` hands over the whole reply, or nothing if the call went wrong. The questions
 * that come back are used twice: the phone gets them in the `review` event, and `finish_ask` writes them into the table
 * `questions` under the same ids. Later the practice page draws from those rows, and the Python relay gives each one
 * the vector that makes it searchable (`backfill_embeddings`). For the asks that the Python relay answers itself it has
 * a function of the same name.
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
 * `run_ask` calls it the moment the model has closed its list of answers, while the reviews are still being written,
 * and `emit` sends the result to the phone. If that early look has missed the answers, the call comes at the end of the
 * reply instead, so no ask with an answer goes without this event. `replay` does not need it, because it builds the
 * event from the stored rows. In the app `AskItem.apply` then shows the answers, and the next question in line may go
 * out.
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
     *
     * The test writes a reply as a careless model might send it, and no model is asked. `build_questions` reads all of
     * it, then `answer_event` reads the same answers, as both do for `run_ask`. The checks go through the fields one by
     * one, and a reply that is missing altogether must give no questions. The last two look at the quick event: 12
     * seconds are late for a limit of 10, and the second answer reads the same there as in the review.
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
