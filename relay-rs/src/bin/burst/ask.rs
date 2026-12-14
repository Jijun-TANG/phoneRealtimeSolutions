//! One ask as a phone sends it: the whole request on an open socket, the stream read to its end.

use memchr::memmem;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
};
use uuid::Uuid;

const BOUNDARY: &str = "askrelay-burst-7f3a9c";

/**
 * Makes a photo no one will open: the first bytes of a JPEG, which the relays check, then noise. Always the same.
 *
 * Args:
 * - `size` (`usize`): in bytes, reached or passed by a few.
 *
 * Returns:
 * `Vec<u8>`: the photo.
 */
pub(crate) fn photo(size: usize) -> Vec<u8> {
    let mut photo = vec![0xff, 0xd8, 0xff, 0xe0];
    let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
    while photo.len() < size {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        photo.extend_from_slice(&x.to_le_bytes());
    }
    photo
}

/**
 * Builds a whole ask ahead of time, head and form in one piece, so that sending it is a single write.
 *
 * Args:
 * - `base` (`&str`): host and port of the relay.
 * - `session` (`Uuid`): the session of the phone.
 * - `token` (`&str`): the token of its user.
 * - `key` (`Uuid`): the Idempotency-Key.
 * - `photo` (`&[u8]`): the one photo of the ask.
 * - `note` (`Option<&str>`): set to slow the fake model down, `fake:ttfa=1`.
 *
 * Returns:
 * `Vec<u8>`: the HTTP request, with a deadline of 10 seconds.
 */
pub(crate) fn ask_request(
    base: &str,
    session: Uuid,
    token: &str,
    key: Uuid,
    photo: &[u8],
    note: Option<&str>,
) -> Vec<u8> {
    let mut body = Vec::with_capacity(photo.len() + 640);
    body.extend_from_slice(
        format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n10\r\n").as_bytes(),
    );
    if let Some(note) = note {
        body.extend_from_slice(
            format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\n{note}\r\n").as_bytes(),
        );
    }
    body.extend_from_slice(
        format!("--{BOUNDARY}\r\nContent-Disposition: form-data; name=\"images\"; filename=\"q.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n").as_bytes(),
    );
    body.extend_from_slice(photo);
    body.extend_from_slice(format!("\r\n--{BOUNDARY}--\r\n").as_bytes());
    let mut out = format!(
        "POST /v1/sessions/{session}/asks HTTP/1.1\r\nHost: {base}\r\nAuthorization: Bearer {token}\r\nIdempotency-Key: {key}\r\n\
         X-Client-Prep-Ms: 30\r\nContent-Type: multipart/form-data; boundary={BOUNDARY}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )
    .into_bytes();
    out.extend_from_slice(&body);
    out
}

/**
 * Finds a string field of the last `done` event, whatever the JSON spacing: the two relays differ there.
 *
 * Args:
 * - `buf` (`&[u8]`): the reply so far, HTTP head and chunk sizes included.
 * - `name` (`&str`): the field.
 *
 * Returns:
 * `Option<String>`: its value, `None` without a `done` event or without the field.
 */
fn done_field(buf: &[u8], name: &str) -> Option<String> {
    let done = memmem::rfind(buf, b"event: done")?;
    let key = format!("\"{name}\"");
    let at = done + memmem::find(&buf[done..], key.as_bytes())? + key.len();
    let open = at + buf[at..].iter().position(|b| *b == b'"')? + 1;
    let close = open + buf[open..].iter().position(|b| *b == b'"')?;
    Some(String::from_utf8_lossy(&buf[open..close]).into_owned())
}

/** What the `done` event of an ask says. */
pub(crate) struct Reply {
    pub(crate) ask_id: Option<String>,
    pub(crate) status: Option<String>,
}

/**
 * Sends one ask on an open connection and reads the stream to its `done` event.
 *
 * Args:
 * - `stream` (`TcpStream`): the connection, not used for anything else.
 * - `request` (`Vec<u8>`): what `ask_request` built.
 *
 * Returns:
 * `Reply`: without id and status when the connection broke before the end.
 */
pub(crate) async fn ask(mut stream: TcpStream, request: Vec<u8>) -> Reply {
    if stream.write_all(&request).await.is_err() {
        return Reply { ask_id: None, status: None };
    }
    let (mut buf, mut chunk) = (Vec::new(), vec![0u8; 16 * 1024]);
    loop {
        let n = stream.read(&mut chunk).await.unwrap_or(0);
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
        if memmem::find(&buf, b"event: done").is_some() && buf.ends_with(b"\n\n") {
            break;
        }
    }
    Reply { ask_id: done_field(&buf, "ask_id"), status: done_field(&buf, "status") }
}
