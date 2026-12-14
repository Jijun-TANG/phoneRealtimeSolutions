//! The upload form of an ask: split in memory, then checked against the limits of the relay.

use axum::{body::Bytes, http::StatusCode};
use memchr::memmem;

use crate::config::{Config, DEADLINES};

/** What a phone sends with an ask, as it was sent. */
pub(super) struct Form {
    deadline: Option<String>,
    pub(super) note: Option<String>,
    pub(super) images: Vec<Bytes>,
}

impl Form {
    /**
     * Checks the form against what this relay accepts.
     *
     * Args:
     * - `cfg` (`&Config`): the default deadline and the limits of the photos.
     *
     * Returns:
     * `Result<f64, (StatusCode, String)>`: the deadline in seconds, or the status (413, 415, 422) and the sentence of
     * the refusal.
     */
    pub(super) fn check(&self, cfg: &Config) -> Result<f64, (StatusCode, String)> {
        let invalid = |detail: String| Err((StatusCode::UNPROCESSABLE_ENTITY, detail));
        let deadline = match self.deadline.as_deref().map(str::parse::<f64>) {
            None => cfg.default_deadline,
            Some(Ok(deadline)) => deadline,
            Some(Err(_)) => return invalid("deadline_s must be a number".into()),
        };
        if !DEADLINES.iter().any(|tier| f64::from(*tier) == deadline) {
            return invalid(format!("deadline_s must be one of {DEADLINES:?}"));
        }
        if self.images.is_empty() || self.images.len() > cfg.max_images {
            return invalid(format!("send 1 to {} images", cfg.max_images));
        }
        for image in &self.images {
            if image.len() > cfg.max_image_bytes {
                return Err((StatusCode::PAYLOAD_TOO_LARGE, "image too large".into()));
            }
            if !image.starts_with(&[0xff, 0xd8, 0xff]) {
                return Err((StatusCode::UNSUPPORTED_MEDIA_TYPE, "images must be JPEG".into()));
            }
        }
        Ok(deadline)
    }
}

/**
 * Finds the value of `name="…"` in a part's headers, not the tail of `filename="…"`.
 *
 * Args:
 * - `head` (`&str`): the headers of one part.
 *
 * Returns:
 * `&str`: the name of the field, empty when there is none.
 */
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

/**
 * Splits a multipart/form-data body in memory. The photos are slices of the body: no copy.
 *
 * Args:
 * - `content_type` (`&str`): the Content-Type header of the request. It gives the boundary.
 * - `body` (`&Bytes`): the whole upload.
 *
 * Returns:
 * `Option<Form>`: the fields this relay knows, not checked yet. `None` when no boundary is given.
 */
pub(super) fn parse_multipart(content_type: &str, body: &Bytes) -> Option<Form> {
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

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * A photo may hold dashes and blank lines: its bytes come out as they went in. `filename` before `name` is fine.
     */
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
}
