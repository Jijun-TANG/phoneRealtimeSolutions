//! The photo store: any S3-compatible server at S3_ENDPOINT. One PUT, signed by hand
//! (AWS Signature Version 4) with the hashing crates already in the project: no AWS SDK.

use std::time::{SystemTime, UNIX_EPOCH};

use axum::body::Bytes;
use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::config::Config;

fn hmac256(key: &[u8], msg: &[u8]) -> Vec<u8> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("any key length");
    mac.update(msg);
    mac.finalize().into_bytes().to_vec()
}

/// ("20261206T214500Z", "20261206") from a Unix time, without a date crate (days to civil, H. Hinnant).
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

/// The Authorization header of one request. Pure, so a test can check it against a known vector.
fn authorization(access: &str, secret: &str, host: &str, path: &str, payload_hash: &str, amz_date: &str, date: &str) -> String {
    let canonical = format!(
        "PUT\n{path}\n\nhost:{host}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n\n\
         host;x-amz-content-sha256;x-amz-date\n{payload_hash}"
    );
    let scope = format!("{date}/us-east-1/s3/aws4_request");
    let to_sign = format!("AWS4-HMAC-SHA256\n{amz_date}\n{scope}\n{}", hex::encode(Sha256::digest(canonical.as_bytes())));
    let mut key = hmac256(format!("AWS4{secret}").as_bytes(), date.as_bytes());
    for part in ["us-east-1", "s3", "aws4_request"] {
        key = hmac256(&key, part.as_bytes());
    }
    let signature = hex::encode(hmac256(&key, to_sign.as_bytes()));
    format!("AWS4-HMAC-SHA256 Credential={access}/{scope}, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature={signature}")
}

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

/// Store the photos. Returns [{page, key, sha256, bytes}] for asks.images. A photo that cannot be
/// stored is logged (its key only) and left out: the answer is still delivered.
pub async fn put_images(http: &reqwest::Client, cfg: &Config, session: Uuid, ask: Uuid, images: &[Bytes]) -> Value {
    let mut stored = Vec::new();
    for (page, image) in images.iter().enumerate() {
        let key = format!("sessions/{session}/{ask}-{}.jpg", page + 1);
        match put(http, cfg, &key, image.clone()).await {
            Ok(sha256) => stored.push(json!({"page": page + 1, "key": key, "sha256": sha256, "bytes": image.len()})),
            Err(err) => eprintln!("ask {ask}: photo {} not stored: {err}", page + 1),
        }
    }
    Value::Array(stored)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dates_are_formatted_without_a_date_crate() {
        assert_eq!(utc_stamp(0), ("19700101T000000Z".to_string(), "19700101".to_string()));
        assert_eq!(utc_stamp(951_782_400), ("20000229T000000Z".to_string(), "20000229".to_string())); // a leap day
        assert_eq!(utc_stamp(1_796_601_600 + 3_723).0, "20261207T010203Z");
    }

    #[test]
    fn the_signature_is_stable_and_depends_on_every_signed_part() {
        let sign = |secret: &str, path: &str, hash: &str| authorization("key", secret, "127.0.0.1:9000", path, hash, "20261207T010203Z", "20261207");
        let base = sign("secret", "/bucket/a.jpg", "00");
        assert!(base.starts_with("AWS4-HMAC-SHA256 Credential=key/20261207/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature="));
        assert_eq!(base.rsplit('=').next().unwrap().len(), 64);
        assert_eq!(base, sign("secret", "/bucket/a.jpg", "00"));
        assert_ne!(base, sign("other", "/bucket/a.jpg", "00"));
        assert_ne!(base, sign("secret", "/bucket/b.jpg", "00"));
        assert_ne!(base, sign("secret", "/bucket/a.jpg", "01"));
    }
}
