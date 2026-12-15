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
     * Between `parse_multipart` and `decide`, `create_ask` asks here whether the form may go on. One that is refused
     * never gets a key, a flight or a row. Everything it looks at is in memory already, so nothing is awaited. The
     * deadline it returns has work to do later in `run_ask`: it chooses the model (`Config.profile_for`) and sets the
     * clock of `spawn_deadline_watcher`. The Python relay turns the same mistakes away with the same status, in its own
     * `create_ask` and in `_read_photos`.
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
 * Every part of an upload begins with a few lines that describe it, and `parse_multipart` passes them here, one part
 * after the other. The name that comes back decides what becomes of the content: the deadline, the note, one of the
 * photos, or nothing at all. The app writes both names into the line of a photo (`multipartBody`), so they have to be
 * told apart.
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
 * An ask arrives as one long body, in which a line that the phone has chosen, the boundary, separates the parts.
 * `create_ask` comes here when the token is good and the key has been read, and hands the result straight on to
 * `Form.check`. The upload is complete by then, so nothing is awaited. The slices travel on to the model call and, once
 * the answer is out, to the photo store. In the Python relay FastAPI does this work before its `create_ask` begins.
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
     *
     * The test writes an upload by hand, with two photos that contain what usually ends a part: two dashes and an empty
     * line. `parse_multipart` reads it as it would for `create_ask`, but there is no server, and `Form.check` takes no
     * part. The checks look at the deadline, the note, the number of photos and the bytes of the second one. At the end
     * comes a request that is no form at all, and nothing must come back for it.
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
