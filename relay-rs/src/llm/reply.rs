//! The model's reply, read while it arrives and once it is whole. Pure.

use serde_json::Value;

/**
 * Finds the `answers` array in a reply still being written, as soon as it is complete.
 *
 * The same cases as scan_answers() in the Python relay: shared/scanner_cases.json.
 *
 * `Reply.feed` calls it after each new piece of text, until it has given the answers once. They then travel through
 * `stream` to `run_ask`, which sends them to the phone while the model is still writing the reviews. That is why the
 * answer comes quickly: the prompt makes the model write `answers` first, and this finds the end of them. It keeps
 * nothing between two calls, so the scans of several asks cannot disturb each other.
 *
 * Args:
 * - `buf` (`&str`): all the text received so far.
 *
 * Returns:
 * `Option<Vec<Value>>`: every answer, or `None` while the array is open or when it is not valid JSON. Never a part
 * of it.
 */
pub(super) fn scan_answers(buf: &str) -> Option<Vec<Value>> {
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

/**
 * Reads the model's JSON reply once it is whole. Code fences or prose around the object are tolerated.
 *
 * `Reply.finish` calls it once for a reply, and only when the model has stopped in the normal way: after a refusal or a
 * cut the text is not looked at. The object becomes the `data` of the `Final`, and `build_questions` makes the review
 * from it. When there is none, the reason given here stands in `llm_calls`, together with the beginning of the reply.
 *
 * Args:
 * - `text` (`&str`): the whole reply.
 *
 * Returns:
 * `Result<Value, String>`: the object, or why there is none.
 */
pub(super) fn parse_reply(text: &str) -> Result<Value, String> {
    match (text.find('{'), text.rfind('}')) {
        (Some(start), Some(end)) if end > start => {
            serde_json::from_str(&text[start..=end]).map_err(|problem| problem.to_string())
        }
        _ => Err("no JSON object in the reply".into()),
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::config;

    /**
     * Whatever the cut, the scanner gives nothing or the whole array.
     *
     * The same file as `test_scanner_cases_shared_with_the_rust_relay` in relay-py/tests/test_api.py.
     *
     * The test finds the file through `root` and takes one case after the other. `scan_answers` first gets the whole
     * text, then every shorter beginning of it, as if the stream had just come that far. That is how `Reply.feed` uses
     * it, where nobody knows at which letter the next piece ends. The Python test makes the same checks on the same
     * cases, so the two scanners cannot drift apart unnoticed.
     */
    #[test]
    fn scanner_agrees_with_the_python_relay_on_the_shared_cases() {
        let cases: Vec<Value> =
            serde_json::from_str(&std::fs::read_to_string(config::root().join("shared/scanner_cases.json")).unwrap())
                .unwrap();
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

    /**
     * Text around the object does no harm; a reply without one, or cut inside it, is an error.
     *
     * `parse_reply` gets short texts from the test, and neither a model nor a stream is involved. A reply may look like
     * the good ones when the schema is only described in the prompt (`LLM_STRUCTURED=prompt`) and nothing forces the
     * model to keep to it. The bad ones must come back as an error, because `Reply.finish` then ends the call as failed
     * instead of showing an empty review.
     */
    #[test]
    fn reply_is_parsed_through_fences_and_prose() {
        assert_eq!(parse_reply("```json\n{\"answers\": []}\n```").unwrap(), json!({"answers": []}));
        assert_eq!(parse_reply("Here it is: {\"a\": {\"b\": 1}} done").unwrap()["a"]["b"], 1);
        assert!(
            parse_reply("no object here").is_err() && parse_reply("} {").is_err() && parse_reply("{\"cut\": ").is_err()
        );
    }
}
