"""Environment -> constants, read once at import. Also: deadline profiles and token signing."""

from __future__ import annotations

import hashlib
import hmac
import os
import re
import socket
import subprocess
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any
from uuid import UUID

from dotenv import load_dotenv

ROOT = Path(__file__).resolve().parents[2]  # repository root (holds .env and shared/)
load_dotenv(ROOT / ".env")  # variables already in the environment win


def _env(name: str, default: Any, cast: Callable[[str], Any] = str) -> Any:
    """Read one setting from the environment.

    While `config.py` is imported, this runs once for each setting at the top level, after `load_dotenv` has put the
    lines of `.env` into the environment, and `_resolve` uses it for each `PROFILE_*`. Nothing reads the environment
    again later, so a change in `.env` needs a restart; the tests set the environment before the app is imported
    (`RELAY_ENV` in `tests/harness.py`), and afterwards patch the constants of the module themselves. A number that
    cannot be read stops the Python relay here, where `number` in `relay-rs/src/config.rs` takes the default instead.

    Args:
        name (str): The variable.
        default (Any): The value when the variable is unset or empty. Used as it is, never cast.
        cast (Callable[[str], Any]): Turns the text into the value.

    Returns:
        Any: The setting.

    Raises:
        ValueError: The text is not what `cast` takes. The relay then does not start.
    """
    raw = os.getenv(name)
    return default if raw in (None, "") else cast(raw)


def _mac(key: str, fallback: str) -> str:
    """Ask macOS for one of the names of this computer.

    Only the two lines that fill `RELAY_NAME` and `PUBLIC_URL` call this, and only when `.env` leaves them empty, while
    `config.py` is imported and before any request. `scutil` is the program of macOS that knows these names; on another
    system the call fails and the host name stands in. The relay's name then appears in `/healthz`, where the app reads
    the name it shows, and `PUBLIC_URL` goes into every link and QR code for a phone and decides where passkeys work.

    Args:
        key (str): What `scutil --get` calls it: ComputerName, LocalHostName.
        fallback (str): The name to use when macOS has none, or when this is not a Mac.

    Returns:
        str: The name.
    """
    try:
        out = subprocess.run(["scutil", "--get", key], capture_output=True, text=True, timeout=2)
        return out.stdout.strip() or fallback
    except (OSError, subprocess.SubprocessError):
        return fallback


# --- identity and auth
RELAY_SECRET = _env("RELAY_SECRET", "")
RELAY_NAME = _env("RELAY_NAME", "") or _mac("ComputerName", socket.gethostname())
PUBLIC_URL = _env("PUBLIC_URL", "") or f"http://{_mac('LocalHostName', socket.gethostname())}.local:8000"

# --- accounts. Email + password always works. Empty = that sign-in is off.
SIGN_UP = _env("SIGN_UP", "open")  # open: anyone may make an account. invite: only with a code of app.account invite
GOOGLE_CLIENT_ID = _env("GOOGLE_CLIENT_ID", "")  # the iOS OAuth client id: the audience of Google ID tokens
APPLE_BUNDLE_ID = _env("APPLE_BUNDLE_ID", "")  # the app's bundle id: the audience of Apple identity tokens
GOOGLE_JWKS_URL = _env("GOOGLE_JWKS_URL", "https://www.googleapis.com/oauth2/v3/certs")  # overridden by tests only
APPLE_JWKS_URL = _env("APPLE_JWKS_URL", "https://appleid.apple.com/auth/keys")
SUPABASE_AUTH_URL = _env("SUPABASE_AUTH_URL", "").rstrip("/")  # the auth server of a Supabase project
SUPABASE_KEY = _env("SUPABASE_KEY", "")  # its publishable key: no secret, /v1/auth/config tells it to the page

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
        """Write the profile the way PROFILE_* spells it.

        Python calls this wherever a profile becomes text: `lifespan` writes the four profiles into the line that says
        the relay is ready, and `create_session` puts them into its reply as `profiles`. The app keeps that map and
        shows it on its LLM settings screen, the model of each time limit. The Rust relay writes its profiles the same
        way with its `Display`, so both relays describe one `.env` in the same words.

        Returns:
            str: `model@effort+fast`, without the parts that are not set.
        """
        return self.model + (f"@{self.effort}" if self.effort else "") + ("+fast" if self.fast else "")


def parse_profile(text: str) -> Profile:
    """Read a profile as PROFILE_* spells it.

    `_resolve` calls this while `config.py` is imported, for a `PROFILE_*` that is set and for the built-in defaults of
    Claude, so the four profiles are fixed before the first request. Tests build profiles with it for the request
    builders, such as `anthropic_request`. `parse_profile` in `relay-rs/src/config.rs` reads the same text the same way,
    and `test_profiles_and_anthropic_request_shape` and the Rust test `profiles_parse_and_resolve_like_the_python_relay`
    hold both to the same examples.

    Args:
        text (str): `model[@effort[+fast]]`. A `+` before any `@` belongs to the model's name. A flag other than
            `fast` is ignored.

    Returns:
        Profile: Without an effort when the text names none.
    """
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
    """Choose the profile of one tier: PROFILE_<tier> first, then LLM_MODEL, then the provider's default.

    It runs four times while `config.py` is imported, once for each deadline of `DEADLINES`, and fills `PROFILES`. From
    then on `profile_for` only looks the profile up, for every ask, and `check` refuses to start when one of them came
    out without a model. `resolve_profile` in the Rust relay makes the same choice from the same `.env`, so a time limit
    is answered by the same model whichever relay takes the ask.

    Args:
        tier (int): The deadline of the tier, in seconds.

    Returns:
        Profile: With an empty model when nothing names one: check() then refuses to start.
    """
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
    """Find the profile of the smallest tier that covers a deadline.

    `run_ask` calls this at the start of each ask, with the time limit that `create_ask` has accepted, and the profile
    names the model of the `accepted` event and of the call itself. `anthropic_warm` calls it with `DEFAULT_DEADLINE`
    for the one billed warm-up request that compiles the schema. It only looks into `PROFILES`, so nothing waits here;
    the Rust relay has its own `Config.profile_for`, which chooses the same way.

    Args:
        deadline_s (float): The time limit of an ask, in seconds.

    Returns:
        Profile: The largest tier's when the deadline is longer than all of them.
    """
    return PROFILES[min((tier for tier in PROFILES if tier >= deadline_s), default=max(PROFILES))]


def check() -> None:
    """Fail closed at startup on a configuration that can't work.

    `lifespan` calls this before the database is opened, and so do `main` of `app.account` and of `app.pair`;
    `app.purge` does not. The tests call it too: `providers` and `project` after they have switched a provider on, and
    the tests of the settings once for each value that must be refused. `PRACTICE_SCOPE=all` beside an open door is
    refused because `get_question` and `next_question` would then give every stranger with an account the questions of
    all users, and `question_image` their photos. The Rust relay has a `check` of its own, which leaves out what only
    this relay serves: `SIGN_UP`, `PRACTICE_SCOPE`, Apple, Google and Supabase, whose routes it passes on.

    Raises:
        SystemExit: Names the setting to correct.
    """
    if len(RELAY_SECRET) < 32:
        raise SystemExit("RELAY_SECRET is missing or shorter than 32 characters (openssl rand -hex 32)")
    if PROVIDER not in PROVIDERS:
        raise SystemExit(f"LLM_PROVIDER must be one of {', '.join(PROVIDERS)}")
    missing = [f"PROFILE_{t}" for t, p in PROFILES.items() if not p.model]
    if missing:
        raise SystemExit(f"LLM_PROVIDER={PROVIDER} needs LLM_MODEL (or {', '.join(missing)})")
    if STRUCTURED not in ("schema", "prompt"):
        raise SystemExit("LLM_STRUCTURED must be schema or prompt")
    if SIGN_UP not in ("open", "invite"):  # a typing mistake must not open the relay to everyone
        raise SystemExit("SIGN_UP must be open or invite")
    if PRACTICE_SCOPE == "all" and SIGN_UP == "open":  # every stranger would read everybody's questions
        raise SystemExit("PRACTICE_SCOPE=all shows everyone's questions to everyone: set SIGN_UP=invite with it")
    if GOOGLE_CLIENT_ID and not re.fullmatch(r"[0-9]+-[0-9a-z]+\.apps\.googleusercontent\.com", GOOGLE_CLIENT_ID):
        raise SystemExit(
            "GOOGLE_CLIENT_ID must be an OAuth client id: <digits>-<letters and digits>.apps.googleusercontent.com"
        )
    for name, url in (("GOOGLE_JWKS_URL", GOOGLE_JWKS_URL), ("APPLE_JWKS_URL", APPLE_JWKS_URL)):
        # Whoever answers at this URL decides which ID tokens are genuine: TLS, or this machine itself.
        if not url.startswith(("https://", "http://127.0.0.1:", "http://localhost:")):
            raise SystemExit(f"{name} must be an https:// URL")
    if SUPABASE_AUTH_URL:
        if not re.fullmatch(r"(https://[^\s/?#@]+|http://(127\.0\.0\.1|localhost):\d+)/auth/v1", SUPABASE_AUTH_URL):
            raise SystemExit("SUPABASE_AUTH_URL must be https://<project>.supabase.co/auth/v1")
        if not re.fullmatch(r"sb_publishable_[\w-]+", SUPABASE_KEY):  # a secret key here would be told to everyone
            raise SystemExit("SUPABASE_KEY must be the project's publishable key (sb_publishable_...)")


def make_token(user_id: UUID, version: int) -> str:
    """Sign a user token: <user id hex>.<HMAC-SHA256(RELAY_SECRET, 'user_id:version')>.

    `auth_result` calls this as the last step of every sign-in, `main` of `app.pair` for the token behind its QR code,
    and `_accepts` in `users.py` to check a token: it signs again and compares, so no token is ever stored. The Rust
    relay computes the same signature with `Config.signature` from the same `RELAY_SECRET`, which is why a token made
    here opens the ask path there. After a restart with another `RELAY_SECRET` no earlier token works, and no challenge
    given out before either, since `_challenge_mac` signs them with the same secret.

    Args:
        user_id (UUID): Who the token speaks for.
        version (int): The user's token_version. Raising it in the database ends every token signed before.

    Returns:
        str: The bearer token, the same on each call with the same arguments.
    """
    sig = hmac.new(RELAY_SECRET.encode(), f"{user_id}:{version}".encode(), hashlib.sha256).hexdigest()
    return f"{user_id.hex}.{sig}"
