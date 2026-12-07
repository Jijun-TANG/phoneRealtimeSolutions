"""Environment -> constants, read once at import. Also: deadline profiles and token signing."""
from __future__ import annotations

import hashlib
import hmac
import os
import socket
import subprocess
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

from dotenv import load_dotenv

ROOT = Path(__file__).resolve().parents[2]  # repository root (holds .env and shared/)
load_dotenv(ROOT / ".env")  # variables already in the environment win


def _env(name: str, default, cast=str):
    raw = os.getenv(name)
    return default if raw in (None, "") else cast(raw)


def _mac(key: str, fallback: str) -> str:
    try:
        out = subprocess.run(["scutil", "--get", key], capture_output=True, text=True, timeout=2)
        return out.stdout.strip() or fallback
    except (OSError, subprocess.SubprocessError):
        return fallback


# --- identity and auth
RELAY_SECRET = _env("RELAY_SECRET", "")
RELAY_NAME = _env("RELAY_NAME", "") or _mac("ComputerName", socket.gethostname())
PUBLIC_URL = _env("PUBLIC_URL", "") or f"http://{_mac('LocalHostName', socket.gethostname())}.local:8000"

# --- stores
DATABASE_URL = _env("DATABASE_URL", "postgresql://askrelay:askrelay@127.0.0.1:5432/askrelay")
S3_ENDPOINT = _env("S3_ENDPOINT", "http://127.0.0.1:9000")
S3_ACCESS_KEY = _env("S3_ACCESS_KEY", "askrelay")
S3_SECRET_KEY = _env("S3_SECRET_KEY", "askrelay-secret")
S3_BUCKET = _env("S3_BUCKET", "askrelay")
EMBED_MODEL = _env("EMBED_MODEL", "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2")
EMBED_DIM = 384
EMBED_EVERY_S = _env("EMBED_EVERY_S", 30.0, float)  # how often questions without an embedding are picked up

# --- behaviour
DEADLINES: tuple[float, ...] = (5, 10, 30, 60)
DEFAULT_DEADLINE = _env("RESPONSE_WAIT_MAX_SECONDS", 10.0, float)
GRACE = _env("REVIEW_GRACE_SECONDS", 30.0, float)
MAX_IMAGES = _env("MAX_IMAGES_PER_ASK", 4, int)
MAX_IMAGE_BYTES = _env("MAX_IMAGE_BYTES", 8_000_000, int)
PRACTICE_SCOPE = _env("PRACTICE_SCOPE", "own")  # own | all
RETENTION_DAYS = _env("RETENTION_DAYS", 30, int)
REPLY_LANGUAGE = _env("REPLY_LANGUAGE", "")

# --- LLM
PROVIDER = _env("LLM_PROVIDER", "anthropic")
_PRESETS = {  # OpenAI-compatible providers: default base URL and structured-output mode
    "openai": ("https://api.openai.com/v1", "schema"),
    "openrouter": ("https://openrouter.ai/api/v1", "schema"),
    "xai": ("https://api.x.ai/v1", "schema"),
    "agent": ("http://127.0.0.1:8642/v1", "prompt"),  # a running agent on a local port (Hermes default)
}
PROVIDERS = ("anthropic", "fake", *_PRESETS)
BASE_URL = _env("LLM_BASE_URL", "") or _PRESETS.get(PROVIDER, ("", ""))[0]
API_KEY = _env("LLM_API_KEY", "")
STRUCTURED = _env("LLM_STRUCTURED", "") or _PRESETS.get(PROVIDER, ("", "schema"))[1]  # schema | prompt
WARM = _env("LLM_WARM", "connection")  # off | connection | schema
LLM_MODEL = _env("LLM_MODEL", "") or ("hermes-agent" if PROVIDER == "agent" else "")
FAKE_TTFA_S = _env("FAKE_TTFA_S", 0.06, float)  # fake model: seconds until the answers, then until the review
FAKE_REVIEW_S = _env("FAKE_REVIEW_S", 0.06, float)


@dataclass(frozen=True)
class Profile:
    """What answers one deadline tier: model@effort[+fast]."""

    model: str
    effort: str | None = None  # None: send no effort. "off": thinking disabled (models that allow it).
    fast: bool = False

    def __str__(self) -> str:
        return self.model + (f"@{self.effort}" if self.effort else "") + ("+fast" if self.fast else "")


def parse_profile(text: str) -> Profile:
    model, _, rest = text.strip().partition("@")
    effort, _, flag = rest.partition("+")
    return Profile(model.strip(), effort.strip() or None, flag.strip() == "fast")


_ANTHROPIC_DEFAULTS = {
    5: "claude-haiku-5-5@off",  # Opus 5.5 always thinks first; Haiku 5.5 with thinking off is the fastest
    10: "claude-opus-5-5@low",
    30: "claude-opus-5-5@medium",
    60: "claude-opus-5-5@high",
}
_TIER_EFFORT = {5: "low", 10: "low", 30: "medium", 60: "high"}


def _resolve(tier: int) -> Profile:
    explicit = _env(f"PROFILE_{tier}", "")
    if explicit:
        return parse_profile(explicit)
    if LLM_MODEL:  # one model for every deadline; only Claude gets an effort by default
        return Profile(LLM_MODEL, _TIER_EFFORT[tier] if PROVIDER == "anthropic" else None)
    if PROVIDER == "anthropic":
        return parse_profile(_ANTHROPIC_DEFAULTS[tier])
    return Profile(PROVIDER if PROVIDER == "fake" else "")


PROFILES: dict[int, Profile] = {int(d): _resolve(int(d)) for d in DEADLINES}


def profile_for(deadline_s: float) -> Profile:
    """The profile of the smallest tier that covers this deadline."""
    return PROFILES[min((tier for tier in PROFILES if tier >= deadline_s), default=max(PROFILES))]


def check() -> None:
    """Fail closed at startup on a configuration that can't work."""
    if len(RELAY_SECRET) < 32:
        raise SystemExit("RELAY_SECRET is missing or shorter than 32 characters (openssl rand -hex 32)")
    if PROVIDER not in PROVIDERS:
        raise SystemExit(f"LLM_PROVIDER must be one of {', '.join(PROVIDERS)}")
    missing = [f"PROFILE_{t}" for t, p in PROFILES.items() if not p.model]
    if missing:
        raise SystemExit(f"LLM_PROVIDER={PROVIDER} needs LLM_MODEL (or {', '.join(missing)})")
    if STRUCTURED not in ("schema", "prompt"):
        raise SystemExit("LLM_STRUCTURED must be schema or prompt")


def make_token(user_id: UUID, version: int) -> str:
    """Signed user token: <user id hex>.<HMAC-SHA256(RELAY_SECRET, 'user_id:version')>."""
    sig = hmac.new(RELAY_SECRET.encode(), f"{user_id}:{version}".encode(), hashlib.sha256).hexdigest()
    return f"{user_id.hex}.{sig}"
