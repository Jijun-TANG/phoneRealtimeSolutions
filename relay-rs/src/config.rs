//! Environment -> constants, read once at startup. Also: deadline profiles and token signing.
//! Mirrors relay-py/app/config.py: the same `.env`, the same names, the same defaults.

use std::{collections::BTreeMap, fmt, path::PathBuf};

use hmac::{Hmac, Mac};
use serde_json::Value;
use sha2::Sha256;
use uuid::Uuid;

/** The deadlines a phone may ask for, in seconds. Each is a tier with its own profile. */
pub(crate) const DEADLINES: [u32; 4] = [5, 10, 30, 60];
/** Every provider of the Python relay. This relay has a client for the first two only. */
const PROVIDERS: [&str; 6] = ["anthropic", "fake", "openai", "openrouter", "xai", "agent"];

/** What answers one deadline tier: model@effort[+fast]. */
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Profile {
    pub(crate) model: String,
    /** None: nothing names one, and Claude is asked for `low`. "off": thinking disabled (models that allow it). */
    pub(crate) effort: Option<String>,
    pub(crate) fast: bool,
}

impl fmt::Display for Profile {
    /**
     * Writes the profile as `.env` spells it, `model@effort+fast`, without the parts that are not set.
     *
     * Args:
     * - `f` (`&mut fmt::Formatter<'_>`): where to write.
     *
     * Returns:
     * `fmt::Result`: the error of the formatter, if any.
     */
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.model)?;
        if let Some(effort) = &self.effort {
            write!(f, "@{effort}")?;
        }
        if self.fast {
            write!(f, "+fast")?;
        }
        Ok(())
    }
}

/**
 * Reads a profile written `model@effort+fast`. The effort is optional, and so is `+fast`, read only after an `@`.
 *
 * Args:
 * - `text` (`&str`): the value of a `PROFILE_*` variable, or one of the defaults.
 *
 * Returns:
 * `Profile`: its model is empty when the text has none. `Config::check` refuses that one.
 */
pub(crate) fn parse_profile(text: &str) -> Profile {
    let text = text.trim();
    let (model, rest) = text.split_once('@').unwrap_or((text, ""));
    let (effort, flag) = rest.split_once('+').unwrap_or((rest, ""));
    Profile {
        model: model.trim().to_string(),
        effort: Some(effort.trim().to_string()).filter(|e| !e.is_empty()),
        fast: flag.trim() == "fast",
    }
}

/** Every setting of the relay, read once and never changed while it runs. */
pub(crate) struct Config {
    pub(crate) relay_secret: String,
    pub(crate) relay_name: String,
    pub(crate) database_url: String,
    pub(crate) s3_host: String,
    pub(crate) s3_access: String,
    pub(crate) s3_secret: String,
    pub(crate) s3_bucket: String,
    pub(crate) default_deadline: f64, // seconds, when the phone names no deadline
    pub(crate) grace: f64,            // seconds the model call may go on after the deadline
    pub(crate) max_images: usize,
    pub(crate) max_image_bytes: usize,
    pub(crate) provider: String,
    pub(crate) profiles: BTreeMap<u32, Profile>,
    pub(crate) fake_ttfa: f64,   // seconds until the answers of the fake model
    pub(crate) fake_review: f64, // seconds from there to its review
    pub(crate) port: u16,
    // The model call. shared/ holds the only copy of the prompt and the schema.
    pub(crate) system_prompt: String,
    pub(crate) answer_schema: Value,
    pub(crate) structured: String, // schema | prompt
    pub(crate) reply_language: Option<String>,
    pub(crate) warm: bool,
    pub(crate) anthropic_url: String,
    pub(crate) anthropic_key: Option<String>, // from .env. Never logged.
    // What this relay does not answer itself goes to the Python relay.
    pub(crate) asks_via: String, // rust | python
    pub(crate) python_relay: String,
}

/**
 * The folder that holds `.env` and `shared/`, where this binary was built.
 *
 * Returns:
 * `PathBuf`: the repository root.
 */
pub(crate) fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().expect("repository root").to_path_buf()
}

/**
 * Reads a variable. One that is missing or empty counts as not set, as in the Python relay.
 *
 * Args:
 * - `name` (`&str`): the variable.
 *
 * Returns:
 * `Option<String>`: its value.
 */
pub(crate) fn env(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.is_empty())
}

/**
 * Reads a number from the environment. A value that is not one counts as not set.
 *
 * Args:
 * - `name` (`&str`): the variable.
 * - `default` (`T`): the value when it is not set.
 *
 * Returns:
 * `T`: the number, in the type of the setting: f64, usize or u16.
 */
fn number<T: std::str::FromStr>(name: &str, default: T) -> T {
    env(name).and_then(|value| value.parse().ok()).unwrap_or(default)
}

/**
 * Asks macOS for a name of this computer.
 *
 * Args:
 * - `key` (`&str`): a name `scutil --get` knows, such as `ComputerName`.
 *
 * Returns:
 * `Option<String>`: `None` when it is not set, or when this is not a Mac.
 */
fn mac_name(key: &str) -> Option<String> {
    let out = std::process::Command::new("scutil").args(["--get", key]).output().ok()?;
    Some(String::from_utf8_lossy(&out.stdout).trim().to_string()).filter(|name| !name.is_empty())
}

/**
 * Chooses what answers a tier: its own `PROFILE_*`, else the one model of `LLM_MODEL`, else the provider's default.
 *
 * Args:
 * - `tier` (`u32`): the deadline in seconds. With `LLM_MODEL` and Claude, it still decides the effort.
 * - `provider` (`&str`): `LLM_PROVIDER`.
 * - `llm_model` (`Option<&str>`): `LLM_MODEL`, one model for every tier.
 * - `explicit` (`Option<&str>`): the `PROFILE_*` of this tier.
 *
 * Returns:
 * `Profile`: without a model when nothing names one. `Config::check` then refuses to start.
 */
fn resolve_profile(tier: u32, provider: &str, llm_model: Option<&str>, explicit: Option<&str>) -> Profile {
    if let Some(explicit) = explicit {
        return parse_profile(explicit);
    }
    let tier_effort = match tier {
        30 => "medium",
        60 => "high",
        _ => "low",
    };
    if let Some(model) = llm_model {
        // one model for every deadline; only Claude gets an effort by default
        let effort = (provider == "anthropic").then(|| tier_effort.to_string());
        return Profile { model: model.to_string(), effort, fast: false };
    }
    if provider == "anthropic" {
        return parse_profile(match tier {
            5 => "claude-haiku-5-5@off", // Opus 5.5 always thinks first; Haiku 5.5 with thinking off is the fastest
            10 => "claude-opus-5-5@low",
            30 => "claude-opus-5-5@medium",
            _ => "claude-opus-5-5@high",
        });
    }
    Profile { model: if provider == "fake" { "fake".into() } else { String::new() }, effort: None, fast: false }
}

impl Config {
    /**
     * Reads `.env`, the environment and `shared/`. Nothing is refused here, `check` does that: a file of `shared/`
     * that cannot be read comes out empty.
     *
     * Returns:
     * `Config`: every setting, its default where nothing is set.
     */
    pub(crate) fn load() -> Config {
        let root = root();
        dotenvy::from_path(root.join(".env")).ok(); // variables already in the environment win
        let provider = env("LLM_PROVIDER").unwrap_or_else(|| "anthropic".into());
        let llm_model = env("LLM_MODEL").or_else(|| (provider == "agent").then(|| "hermes-agent".to_string()));
        let profiles = DEADLINES
            .iter()
            .map(|tier| {
                let explicit = env(&format!("PROFILE_{tier}"));
                (*tier, resolve_profile(*tier, &provider, llm_model.as_deref(), explicit.as_deref()))
            })
            .collect();
        Config {
            relay_secret: env("RELAY_SECRET").unwrap_or_default(),
            relay_name: env("RELAY_NAME").or_else(|| mac_name("ComputerName")).unwrap_or_else(|| "AskRelay".into()),
            database_url: env("DATABASE_URL")
                .unwrap_or_else(|| "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay".into()),
            s3_host: env("S3_ENDPOINT").unwrap_or_else(|| "http://127.0.0.1:9000".into()).replace("http://", ""),
            s3_access: env("S3_ACCESS_KEY").unwrap_or_else(|| "askrelay".into()),
            s3_secret: env("S3_SECRET_KEY").unwrap_or_else(|| "askrelay-secret".into()),
            s3_bucket: env("S3_BUCKET").unwrap_or_else(|| "askrelay".into()),
            default_deadline: number("RESPONSE_WAIT_MAX_SECONDS", 10.0),
            grace: number("REVIEW_GRACE_SECONDS", 30.0),
            max_images: number("MAX_IMAGES_PER_ASK", 4),
            max_image_bytes: number("MAX_IMAGE_BYTES", 8_000_000),
            provider,
            profiles,
            fake_ttfa: number("FAKE_TTFA_S", 0.06),
            fake_review: number("FAKE_REVIEW_S", 0.06),
            port: number("PORT", 8000),
            system_prompt: std::fs::read_to_string(root.join("shared/system_prompt.txt"))
                .unwrap_or_default()
                .trim()
                .to_string(),
            answer_schema: std::fs::read_to_string(root.join("shared/answer_schema.json"))
                .ok()
                .and_then(|text| serde_json::from_str(&text).ok())
                .unwrap_or(Value::Null),
            structured: env("LLM_STRUCTURED").unwrap_or_else(|| "schema".into()),
            reply_language: env("REPLY_LANGUAGE"),
            warm: env("LLM_WARM").as_deref() != Some("off"),
            anthropic_url: env("ANTHROPIC_BASE_URL")
                .unwrap_or_else(|| "https://api.anthropic.com".into())
                .trim_end_matches('/')
                .to_string(),
            anthropic_key: env("ANTHROPIC_API_KEY"),
            asks_via: env("ASKS_VIA").unwrap_or_else(|| "rust".into()),
            python_relay: env("PYTHON_RELAY_URL")
                .unwrap_or_else(|| "http://127.0.0.1:8001".into())
                .trim_end_matches('/')
                .to_string(),
        }
    }

    /**
     * True when this relay answers asks itself.
     *
     * False: it is a pure proxy and every request, asks included, goes to the Python relay. That is the way
     * back (ASKS_VIA=python), and the way for the providers that only have a Python client.
     *
     * Returns:
     * `bool`: the same for the whole run.
     */
    pub(crate) fn native_asks(&self) -> bool {
        self.asks_via == "rust" && matches!(self.provider.as_str(), "fake" | "anthropic")
    }

    /**
     * Fails closed at startup on a configuration that can't work.
     *
     * Returns:
     * `Result<(), String>`: the sentence to print before the relay stops.
     */
    pub(crate) fn check(&self) -> Result<(), String> {
        if self.relay_secret.len() < 32 {
            return Err("RELAY_SECRET is missing or shorter than 32 characters (openssl rand -hex 32)".into());
        }
        if !PROVIDERS.contains(&self.provider.as_str()) {
            return Err(format!("LLM_PROVIDER must be one of {}", PROVIDERS.join(", ")));
        }
        let missing: Vec<String> =
            self.profiles.iter().filter(|(_, p)| p.model.is_empty()).map(|(t, _)| format!("PROFILE_{t}")).collect();
        if !missing.is_empty() {
            return Err(format!("LLM_PROVIDER={} needs LLM_MODEL (or {})", self.provider, missing.join(", ")));
        }
        if !matches!(self.structured.as_str(), "schema" | "prompt") {
            return Err("LLM_STRUCTURED must be schema or prompt".into());
        }
        if !matches!(self.asks_via.as_str(), "rust" | "python") {
            return Err("ASKS_VIA must be rust or python".into());
        }
        if self.native_asks() && self.provider == "anthropic" {
            if self.anthropic_key.is_none() {
                return Err("LLM_PROVIDER=anthropic needs ANTHROPIC_API_KEY in .env. Or ASKS_VIA=python: the Python relay then makes the model calls.".into());
            }
            if self.system_prompt.is_empty() || !self.answer_schema.is_object() {
                return Err("shared/system_prompt.txt and shared/answer_schema.json must be readable".into());
            }
        }
        Ok(())
    }

    /**
     * Picks the profile of the smallest tier that covers a deadline.
     *
     * Args:
     * - `deadline_s` (`f64`): in seconds. Above the last tier, the last one answers.
     *
     * Returns:
     * `&Profile`: what the model call uses.
     */
    pub(crate) fn profile_for(&self, deadline_s: f64) -> &Profile {
        self.profiles
            .iter()
            .find(|(tier, _)| f64::from(**tier) >= deadline_s)
            .or_else(|| self.profiles.iter().next_back())
            .map(|(_, profile)| profile)
            .expect("four profiles")
    }

    /**
     * Computes the second half of a user token: `<user id hex>.<HMAC-SHA256(RELAY_SECRET, 'user_id:version')>`.
     *
     * Args:
     * - `user_id` (`Uuid`): signed in its form with dashes.
     * - `version` (`i32`): `users.token_version`. Raising it ends every token signed before, in this relay within the
     *   30 s a user row is cached.
     *
     * Returns:
     * `String`: the HMAC in hexadecimal.
     */
    pub(crate) fn signature(&self, user_id: Uuid, version: i32) -> String {
        let mut mac = Hmac::<Sha256>::new_from_slice(self.relay_secret.as_bytes()).expect("any key length");
        mac.update(format!("{user_id}:{version}").as_bytes());
        hex::encode(mac.finalize().into_bytes())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /** The same vectors as relay-py/tests/test_api.py and the Swift test `deadlineProfilesMatchTheMacRelay`. */
    #[test]
    fn profiles_parse_and_resolve_like_the_python_relay() {
        assert_eq!(
            parse_profile("claude-opus-5-5@low+fast"),
            Profile { model: "claude-opus-5-5".into(), effort: Some("low".into()), fast: true }
        );
        assert_eq!(
            parse_profile("meta/llama-vision:free"),
            Profile { model: "meta/llama-vision:free".into(), effort: None, fast: false }
        );
        assert_eq!(parse_profile("claude-opus-5-5@low+fast").to_string(), "claude-opus-5-5@low+fast");
        assert_eq!(resolve_profile(5, "anthropic", None, None).to_string(), "claude-haiku-5-5@off");
        assert_eq!(resolve_profile(10, "anthropic", None, None).to_string(), "claude-opus-5-5@low");
        assert_eq!(resolve_profile(30, "anthropic", None, None).to_string(), "claude-opus-5-5@medium");
        assert_eq!(resolve_profile(60, "anthropic", None, None).to_string(), "claude-opus-5-5@high");
        assert_eq!(
            resolve_profile(30, "anthropic", Some("claude-sonnet-5-5"), None).to_string(),
            "claude-sonnet-5-5@medium"
        );
        assert_eq!(resolve_profile(30, "openai", Some("some-model"), None).to_string(), "some-model");
        assert_eq!(resolve_profile(10, "xai", Some("x"), Some("y@high")).to_string(), "y@high");
        assert_eq!(resolve_profile(10, "fake", None, None).to_string(), "fake");
        assert_eq!(resolve_profile(10, "openai", None, None).model, "");
    }
}
