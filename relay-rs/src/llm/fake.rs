//! The fake model: canned questions after a chosen delay. For the tests and the load runs.

use std::{
    sync::{
        atomic::{AtomicUsize, Ordering},
        OnceLock,
    },
    time::Duration,
};

use serde_json::{json, Value};
use tokio::sync::mpsc;

use super::{Event, Final, Request};
use crate::config::Config;

/**
 * Reads how slow the fake model must be for one ask, from a note such as `fake:ttfa=0.4,review=0.1`.
 *
 * It is how a black-box test gets a slow model. Same rule as fake_delays() in the Python relay.
 *
 * `stream` calls it at the start of each ask. The tests and `burst` cannot reach into a relay that runs as another
 * process, so they write the delay into the note: that one ask becomes slow, and the others beside it do not. The app
 * never does this by accident, because the note it sends does not begin with words of the user.
 *
 * Args:
 * - `note` (`Option<&str>`): the note of the ask. One that does not start with `fake:` changes nothing.
 * - `ttfa` (`f64`): the configured seconds until the answers.
 * - `review` (`f64`): the configured seconds from there to the review.
 *
 * Returns:
 * `(f64, f64)`: the two delays, each replaced when the note has a number for it.
 */
fn fake_delays(note: Option<&str>, mut ttfa: f64, mut review: f64) -> (f64, f64) {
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

/**
 * The canned questions: two to choose from and two to fill in, in French and in English.
 *
 * For every photo of an ask `stream` takes one question out of it. The list is built when the first ask comes and is
 * then shared by all of them: if two come first together, one builds it and the other waits for a moment. The Python
 * relay has the same questions in `_FAKE_BANK`, so a test can expect the same kind of reply from both. For the rest of
 * the relay they are ordinary questions, which are stored and later offered for practice like any other.
 *
 * Returns:
 * `&'static Vec<Value>`: each with its `answer` and its `review`, built once.
 */
fn fake_bank() -> &'static Vec<Value> {
    static BANK: OnceLock<Vec<Value>> = OnceLock::new();
    BANK.get_or_init(|| {
        // ponytail: a copy of _FAKE_BANK in relay-py/app/llm/fake.py. Move both to shared/ if a third copy appears.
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

/**
 * One canned question per photo, in turn, at the pace the note or the configuration asks for.
 *
 * `stream_answer` calls it for the provider `fake`, that is in load runs and in most tests. `run_ask` sees no
 * difference to `stream` in `claude.rs`: the answers come through the channel, a small queue between two tasks, and the
 * `Final` comes later. The waiting happens in the task of one ask, so thirty slow asks wait side by side. All asks
 * share one counter, which gives every photo the next question of `fake_bank`. It is an atomic number, which several
 * asks can raise at the same moment without a lock.
 *
 * Args:
 * - `cfg` (`&Config`): the delays when the note gives none.
 * - `request` (`&Request`): the photos, counted but not read, and the note. `fake:fail` in it asks for a failure.
 * - `tx` (`&mpsc::Sender<Event>`): where the answers go, after the first delay.
 *
 * Returns:
 * `Final`: the whole reply, after the second delay; an error, after the first one, when the note asks for a failure.
 */
pub(super) async fn stream(cfg: &Config, request: &Request, tx: &mpsc::Sender<Event>) -> Final {
    static COUNTER: AtomicUsize = AtomicUsize::new(0);
    let bank = fake_bank();
    let picks: Vec<&Value> =
        request.images.iter().map(|_| &bank[COUNTER.fetch_add(1, Ordering::Relaxed) % bank.len()]).collect();
    let (ttfa, review) = fake_delays(request.note.as_deref(), cfg.fake_ttfa, cfg.fake_review);
    tokio::time::sleep(Duration::from_secs_f64(ttfa.max(0.0))).await;
    if request.note.as_deref().is_some_and(|note| note.starts_with("fake:") && note.contains("fail")) {
        return Final::failed("error", "fake", "the fake model failed, as asked".into());
    }
    let answers: Vec<Value> = picks.iter().map(|pick| json!({"answer": pick["answer"], "confidence": 0.9})).collect();
    let _ = tx.send(Event::Answers(answers.clone())).await;
    tokio::time::sleep(Duration::from_secs_f64(review.max(0.0))).await;
    let reviews: Vec<Value> = picks.iter().map(|pick| pick["review"].clone()).collect();
    let data = json!({"answers": answers, "reviews": reviews, "issues": []});
    Final {
        status: "ok",
        model: "fake".into(),
        data: Some(data),
        input_tokens: Some(0),
        output_tokens: Some(0),
        cost_usd: Some(0.0),
        error: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * Only a note that starts with `fake:` counts, and only the numbers in it: a real note never slows an ask.
     *
     * Nothing is prepared and nothing waits: `fake_delays` only reads the note. The cases are those of
     * `test_fake_model_delays_can_come_from_the_note` in the Python tests, so a note that slows one relay slows the
     * other by as much. The last case protects real users, because a note that only mentions the word changes nothing.
     */
    #[test]
    fn fake_delays_follow_the_note_like_the_python_relay() {
        assert_eq!(fake_delays(None, 0.06, 0.06), (0.06, 0.06));
        assert_eq!(fake_delays(Some("fake:ttfa=0.4,review=0.1"), 0.06, 0.06), (0.4, 0.1));
        assert_eq!(fake_delays(Some("fake:ttfa=2"), 0.06, 0.06), (2.0, 0.06));
        assert_eq!(fake_delays(Some("fake:ttfa=soon"), 0.06, 0.06), (0.06, 0.06));
        assert_eq!(fake_delays(Some("a real note, fake:ttfa=9"), 0.06, 0.06), (0.06, 0.06));
    }
}
