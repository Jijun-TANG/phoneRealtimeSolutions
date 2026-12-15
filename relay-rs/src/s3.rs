//! The photo store: any S3-compatible server at S3_ENDPOINT. One PUT, signed by hand
//! (AWS Signature Version 4) with the hashing crates already in the project: no AWS SDK.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tokio::time::{timeout_at, Instant};
use uuid::Uuid;

use crate::config::Config;

/** What the photo store gets for all the photos of an ask together. STORE_LIMIT_S in relay-py/app/photos.py. */
const STORE_LIMIT: Duration = Duration::from_millis(3000);

/**
 * One HMAC-SHA256, the step the signature is made of.
 *
 * `authorization` calls it in a chain: each result is the key of the next call, through the date, the region and the
 * service, until the last one signs the request. The secret key of the photo store enters only the first link, and it
 * never leaves this relay. An HMAC is a checksum that only somebody with the key can compute.
 *
 * Args:
 * - `key` (`&[u8]`): any length.
 * - `msg` (`&[u8]`): what is signed.
 *
 * Returns:
 * `Vec<u8>`: 32 bytes.
 */
fn hmac256(key: &[u8], msg: &[u8]) -> Vec<u8> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("any key length");
    mac.update(msg);
    mac.finalize().into_bytes().to_vec()
}

/**
 * Writes a Unix time the two ways the signature needs it, without a date crate (days to civil, H. Hinnant).
 *
 * `put` calls it at the start of each upload, with the clock of the computer. That clock can be set and can jump, so it
 * serves for these dates only: how long something takes is measured with `Instant`. Both forms go into the signature
 * that `authorization` makes, and the long one is sent as a header too, so that the store can repeat the calculation.
 *
 * Args:
 * - `secs` (`i64`): seconds since 1970, UTC.
 *
 * Returns:
 * `(String, String)`: such as `20261206T214500Z` and `20261206`.
 */
fn utc_stamp(secs: i64) -> (String, String) {
    let (days, rem) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    let z = days + 719_468;
    let (era, doe) = (z.div_euclid(146_097), z.rem_euclid(146_097));
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    let date = format!("{y:04}{m:02}{d:02}");
    (format!("{date}T{:02}{:02}{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60), date)
}

/**
 * Signs the upload of one object, for the region us-east-1, as the Python relay does. Pure, so that a test can
 * check it without a server.
 *
 * When the date and the checksum of the photo are known, `put` calls it just before it sends the request. It writes
 * that request down a second time as a fixed text, and `hmac256` signs it. The photo store does the same on its side
 * and compares, so each value passed in must be exactly the one that is sent. The Python relay has no such function,
 * because there boto3 signs.
 *
 * Args:
 * - `access` (`&str`): the access key.
 * - `secret` (`&str`): the secret key. It only goes into the HMAC.
 * - `host` (`&str`): host and port, as the request sends them.
 * - `path` (`&str`): bucket and key, with the leading slash.
 * - `payload_hash` (`&str`): the SHA-256 of the body, in hexadecimal.
 * - `amz_date` (`&str`): the long form of `utc_stamp`.
 * - `date` (`&str`): the short one.
 *
 * Returns:
 * `String`: the value of the Authorization header.
 */
fn authorization(
    access: &str,
    secret: &str,
    host: &str,
    path: &str,
    payload_hash: &str,
    amz_date: &str,
    date: &str,
) -> String {
    let canonical = format!(
        "PUT\n{path}\n\nhost:{host}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n\n\
         host;x-amz-content-sha256;x-amz-date\n{payload_hash}"
    );
    let scope = format!("{date}/us-east-1/s3/aws4_request");
    let to_sign =
        format!("AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}", hex::encode(Sha256::digest(canonical.as_bytes())));
    let mut key = hmac256(format!("AWS4{secret}").as_bytes(), date.as_bytes());
    for part in ["us-east-1", "s3", "aws4_request"] {
        key = hmac256(&key, part.as_bytes());
    }
    let signature = hex::encode(hmac256(&key, to_sign.as_bytes()));
    format!("AWS4-HMAC-SHA256 Credential={access}/{scope}, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={signature}")
}

/**
 * Uploads one photo. One attempt, without a time limit: `put_images` sets it, and drops this when it passes.
 *
 * `put_images` calls it for one page at a time. The date comes from `utc_stamp` and the signature from `authorization`,
 * and then the photo leaves in one request, through the HTTP client that the whole relay shares. Its checksum ends in
 * `asks.images`, beside the name of the photo. None of this stands in front of an answer: it happens in the task of
 * `spawn_upload` or of `replay`.
 *
 * Args:
 * - `http` (`&reqwest::Client`): the client of the relay.
 * - `cfg` (`&Config`): the address, the bucket and the keys of the photo store.
 * - `key` (`&str`): the name of the object, sent and signed as it is: nothing in it may need escaping.
 * - `body` (`Bytes`): the JPEG.
 *
 * Returns:
 * `Result<String, String>`: the SHA-256 of the photo in hexadecimal, or why it is not stored.
 */
async fn put(http: &reqwest::Client, cfg: &Config, key: &str, body: Bytes) -> Result<String, String> {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|e| e.to_string())?.as_secs() as i64;
    let (amz_date, date) = utc_stamp(secs);
    let hash = hex::encode(Sha256::digest(&body));
    let path = format!("/{}/{key}", cfg.s3_bucket);
    let auth = authorization(&cfg.s3_access, &cfg.s3_secret, &cfg.s3_host, &path, &hash, &amz_date, &date);
    let response = http
        .put(format!("http://{}{path}", cfg.s3_host))
        .header("x-amz-content-sha256", &hash)
        .header("x-amz-date", &amz_date)
        .header("authorization", auth)
        .header("content-type", "image/jpeg")
        .body(body)
        .send()
        .await
        .map_err(|e| e.to_string())?;
    if response.status().is_success() {
        Ok(hash)
    } else {
        Err(format!("the photo store answered {}", response.status()))
    }
}

/**
 * Stores the photos of an ask, one after the other, in `STORE_LIMIT` at most.
 *
 * A photo that cannot be stored is logged (ask, page and reason) and left out: the answer is still delivered. An
 * upload that is dropped at the limit closes its connection. If the store kept that photo after all, the next try
 * writes it again under the same name.
 *
 * `spawn_upload` calls it in a task of its own when the answer is out or the model call is over, and
 * `store_missing_photos` when a phone sends the photos of a finished ask again. One clock runs for all the pages: when
 * its time is over, the page under way is given up and the ones after it are not tried. The uploads of different asks
 * run side by side, each with its own limit. Only when the result holds every page does `done` say that the photos are
 * stored, and the app keeps its copies until then.
 *
 * Args:
 * - `http` (`&reqwest::Client`): the client of the relay.
 * - `cfg` (`&Config`): the photo store.
 * - `session` (`Uuid`): the folder of the photos.
 * - `ask` (`Uuid`): the start of their names.
 * - `images` (`&[Bytes]`): the JPEGs, in the order of the pages.
 * - `stored` (`Vec<Value>`): the pages that an earlier try stored, as below. They are not sent again.
 *
 * Returns:
 * `Vec<Value>`: `{page, key, sha256, bytes}` for `asks.images`, the stored ones only, in the order of the pages.
 */
pub(crate) async fn put_images(
    http: &reqwest::Client,
    cfg: &Config,
    session: Uuid,
    ask: Uuid,
    images: &[Bytes],
    mut stored: Vec<Value>,
) -> Vec<Value> {
    let limit = Instant::now() + STORE_LIMIT;
    for (page, image) in (1..).zip(images) {
        if stored.iter().any(|photo| photo["page"] == page) {
            continue;
        }
        let key = format!("sessions/{session}/{ask}-{page}.jpg");
        match timeout_at(limit, put(http, cfg, &key, image.clone())).await {
            Ok(Ok(sha256)) => stored.push(json!({"page": page, "key": key, "sha256": sha256, "bytes": image.len()})),
            Ok(Err(err)) => eprintln!("ask {ask}: photo {page} not stored: {err}"),
            Err(_) => {
                eprintln!("ask {ask}: photo {page} and later not stored: no answer within {STORE_LIMIT:?}");
                break;
            }
        }
    }
    stored.sort_by_key(|photo| photo["page"].as_i64());
    stored
}

#[cfg(test)]
mod tests {
    use super::*;

    /**
     * The first second, a 29 February of a century year, and a time with every part below ten.
     *
     * `utc_stamp` gets fixed numbers, so neither the clock of the computer nor a photo store plays a part. The dates
     * are compared letter by letter, because `authorization` signs exactly this text. A mistake here would spoil no
     * answer, only uploads: the phone would hear in `done` that its photos are missing.
     */
    #[test]
    fn dates_are_formatted_without_a_date_crate() {
        assert_eq!(utc_stamp(0), ("19700101T000000Z".to_string(), "19700101".to_string()));
        assert_eq!(utc_stamp(951_782_400), ("20000229T000000Z".to_string(), "20000229".to_string())); // a leap day
        assert_eq!(utc_stamp(1_796_601_600 + 3_723).0, "20261207T010203Z");
    }

    /**
     * The same request signs the same twice; another secret, path or photo does not.
     *
     * A small helper in the test signs with a fixed address and a fixed date, and changes one of the three other values
     * at a time. `authorization` is called directly, so no request is sent. The test shows that the same request always
     * gets the same signature, and that every change is seen. That a photo store accepts it is shown elsewhere:
     * `test_ask_streams_answer_first_and_stores_everything` reads a photo back that this relay has uploaded.
     */
    #[test]
    fn the_signature_is_stable_and_depends_on_every_signed_part() {
        let sign = |secret: &str, path: &str, hash: &str| {
            authorization("key", secret, "127.0.0.1:9000", path, hash, "20261207T010203Z", "20261207")
        };
        let base = sign("secret", "/bucket/a.jpg", "00");
        assert!(base.starts_with("AWS4-HMAC-SHA256 Credential=key/20261207/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="));
        assert_eq!(base.rsplit('=').next().unwrap().len(), 64);
        assert_eq!(base, sign("secret", "/bucket/a.jpg", "00"));
        assert_ne!(base, sign("other", "/bucket/a.jpg", "00"));
        assert_ne!(base, sign("secret", "/bucket/b.jpg", "00"));
        assert_ne!(base, sign("secret", "/bucket/a.jpg", "01"));
    }
}
