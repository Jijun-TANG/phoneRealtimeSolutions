//! The model's reply, read while it arrives and once it is whole. Pure.

use serde_json::Value;

/**
 * Finds the `answers` array in a reply still being written, as soon as it is complete.
 *
 * The same cases as scan_answers() in the Python relay: shared/scanner_cases.json.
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

    /** Text around the object does no harm; a reply without one, or cut inside it, is an error. */
    #[test]
    fn reply_is_parsed_through_fences_and_prose() {
        assert_eq!(parse_reply("```json\n{\"answers\": []}\n```").unwrap(), json!({"answers": []}));
        assert_eq!(parse_reply("Here it is: {\"a\": {\"b\": 1}} done").unwrap()["a"]["b"], 1);
        assert!(
            parse_reply("no object here").is_err() && parse_reply("} {").is_err() && parse_reply("{\"cut\": ").is_err()
        );
    }
}
