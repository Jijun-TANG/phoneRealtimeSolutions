"""Signing in, without SQL and without FastAPI: validation, passwords, one-time codes, challenges,
Apple / Google ID tokens with their key sets, passkeys, app codes, and the throttle. accounts.py
makes routes of it.

Nothing here logs what passes through: emails, passwords, codes, nonces and ID tokens stay out
of the logs.
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import logging
import math
import re
import secrets
import ssl
import time
import unicodedata
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from urllib.parse import urlsplit
from uuid import UUID

import certifi
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa

from . import config

log = logging.getLogger("relay.signin")

# ----------------------------------------------------------------------------- validation


def clean_email(raw: str) -> str | None:
    """Stripped and lower-cased: the form an email is stored and looked up in. None: not an address."""
    email = raw.strip().lower()
    local, _, domain = email.partition("@")
    if (len(email) > 254 or not email.isprintable() or any(ch.isspace() for ch in email)
            or not local or not domain or "@" in domain or "." not in domain):
        return None
    return email


def clean_name(raw: str) -> str | None:
    """A display name: stripped, 1 to 80 printable characters. None: not usable."""
    name = raw.strip()
    return name if 1 <= len(name) <= 80 and name.isprintable() else None


def nfkc(password: str) -> str:
    """Every password is normalised before it is hashed or checked: one password, one byte string."""
    return unicodedata.normalize("NFKC", password)


def new_password(raw: str, email: str | None) -> str | None:
    """A password someone wants to set, normalised. None: under 8 or over 128 characters, or the email."""
    password = nfkc(raw)
    if not 8 <= len(password) <= 128 or (email is not None and password.lower() == email):
        return None
    return password


# ------------------------------------------------------------------------------ passwords

SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P = 15, 8, 3  # what a new hash costs: about 0.2 s and 32 MiB. Tests lower it.
HASH_WORKERS, HASH_QUEUE = 2, 8

# scrypt gets threads of its own: on the default pool, sign-ins would wait behind photo uploads
# and embeddings, and those behind sign-ins.
_hash_pool = ThreadPoolExecutor(max_workers=HASH_WORKERS, thread_name_prefix="scrypt")
_hashing = 0  # hashes running or waiting. Only the event loop touches it.


class Busy(Exception):
    """HASH_QUEUE hashes already wait for a worker: answer 429 `busy`, do not queue one more."""


def _scrypt(password: str, salt: bytes, log_n: int, r: int, p: int) -> bytes:
    n = 1 << log_n
    # maxmem: OpenSSL's default (32 MiB) is just under what n = 2^15, r = 8 needs.
    return hashlib.scrypt(password.encode("utf-8", "surrogatepass"), salt=salt, n=n, r=r, p=p, dklen=32,
                          maxmem=2 * 128 * n * r + (1 << 20))


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def _stored(text: str | None) -> tuple[int, int, int, bytes, bytes] | None:
    """A stored hash, `scrypt$<log2 n>$<r>$<p>$<salt b64>$<hash b64>`: its cost travels with it."""
    try:
        scheme, log_n, r, p, salt, key = (text or "").split("$")
        return (int(log_n), int(r), int(p), base64.b64decode(salt), base64.b64decode(key)) if scheme == "scrypt" else None
    except ValueError:
        return None


def _hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    key = _scrypt(password, salt, SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P)
    return f"scrypt${SCRYPT_LOG_N}${SCRYPT_R}${SCRYPT_P}${_b64(salt)}${_b64(key)}"


def _check_password(password: str, stored: str | None) -> bool:
    """One scrypt, always. Without a stored hash (no such account, or an account without a
    password) a dummy is computed: "unknown" must cost what "wrong" costs."""
    parsed = _stored(stored)
    if parsed is None:
        _scrypt(password, bytes(16), SCRYPT_LOG_N, SCRYPT_R, SCRYPT_P)
        return False
    log_n, r, p, salt, key = parsed
    return hmac.compare_digest(_scrypt(password, salt, log_n, r, p), key)


def needs_rehash(stored: str) -> bool:
    """A hash made below today's cost: the login that just verified it stores a new one."""
    parsed = _stored(stored)
    return parsed is None or parsed[0] < SCRYPT_LOG_N or parsed[1] < SCRYPT_R or parsed[2] < SCRYPT_P


def hash_queue_full() -> bool:
    return _hashing >= HASH_WORKERS + HASH_QUEUE


async def _on_hash_pool(work, *args):
    global _hashing
    if hash_queue_full():
        raise Busy
    _hashing += 1
    try:
        return await asyncio.get_running_loop().run_in_executor(_hash_pool, work, *args)
    finally:
        _hashing -= 1


async def hash_password(password: str) -> str:
    """The string to store for a (normalised) password. Raises Busy."""
    return await _on_hash_pool(_hash_password, password)


async def check_password(password: str, stored: str | None) -> bool:
    """Does this (normalised) password match the stored hash? Costs one hash even when there is none. Raises Busy."""
    return await _on_hash_pool(_check_password, password, stored)


# ------------------------------------------------------------------------------- throttle

THROTTLE_ATTEMPTS, THROTTLE_WINDOW_S, THROTTLE_KEYS = 5, 15 * 60.0, 10_000

# ponytail: in memory, so one uvicorn worker, and a restart forgets every count. A table in
# Postgres if the relay ever runs several workers.
# No global counter on purpose: it would be a switch anyone could flip to lock everybody out.
_attempts: dict[str, list[float]] = {}  # key -> when its counted attempts happened (time.monotonic)


def throttled(key: str) -> int:
    """Count one attempt for `key` (a normalised email, or a user id) and return 0; or return the
    seconds until this key may try again. Counted before the secret is checked, cleared by
    `unthrottle` when it was right: guesses sent in parallel cannot outrun the limit."""
    now = time.monotonic()
    recent = [at for at in _attempts.get(key, ()) if now - at < THROTTLE_WINDOW_S]
    if len(recent) >= THROTTLE_ATTEMPTS:
        return max(1, math.ceil(recent[0] + THROTTLE_WINDOW_S - now))
    if key not in _attempts and len(_attempts) >= THROTTLE_KEYS:
        for stale in [k for k, times in _attempts.items() if now - times[-1] >= THROTTLE_WINDOW_S]:
            del _attempts[stale]
        if len(_attempts) >= THROTTLE_KEYS:
            # ponytail: the oldest key is dropped. Filling the table to free one key takes 10 000
            # requests that each cost a hash: slower than waiting out the window.
            del _attempts[next(iter(_attempts))]
    _attempts[key] = [*recent, now]
    return 0


def unthrottle(key: str) -> None:
    """The secret was right: this key starts from zero again."""
    _attempts.pop(key, None)


# ------------------------------------------------------------------- invite and reset codes

INVITE_TTL_S, RESET_TTL_S = 24 * 3600, 3600
_CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def new_code() -> str:
    """An invite or reset code: 10 characters of Crockford base32 (50 bits), shown as XXXXX-XXXXX."""
    code = "".join(secrets.choice(_CROCKFORD) for _ in range(10))
    return f"{code[:5]}-{code[5:]}"


def normalize_code(typed: str) -> str:
    """What someone typed -> what was issued: case, dashes and spaces do not count, O is 0, I and L are 1."""
    return re.sub(r"[\s-]", "", typed.upper()).translate(str.maketrans("OIL", "011"))


def hash_code(code: str) -> str:
    """Codes are stored hashed: sha256 hex of the code exactly as given (normalise a typed one first)."""
    return hashlib.sha256(code.encode("utf-8", "surrogatepass")).hexdigest()


# ----------------------------------------------------------------------------- challenges

CHALLENGE_TTL_S = 600

# ponytail: the spent set is in memory (one worker), so a restart lets a spent challenge be used
# once more until it expires, 10 minutes at most. A table in Postgres if that ever matters.
_spent: dict[bytes, int] = {}  # head of a spent challenge -> its expiry (unix seconds)


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def _unb64url(text: str) -> bytes | None:
    """Strict base64url without padding. Python's decoder skips the characters it does not know."""
    if not isinstance(text, str) or len(text) % 4 == 1 or not re.fullmatch(r"[A-Za-z0-9_-]*", text):
        return None
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def _challenge_mac(purpose: str, head: bytes) -> bytes:
    message = b"challenge:" + purpose.encode() + b":" + head
    return hmac.new(config.RELAY_SECRET.encode(), message, hashlib.sha256).digest()[:16]


def new_challenge(purpose: str) -> str:
    """A stateless challenge, 54 characters: 16 random bytes, its expiry, and this relay's MAC over
    both and the purpose. Purposes: 'signin' (the Apple / Google nonce), 'passkey' (signing in
    with one), 'register:<user id hex>' (adding one)."""
    head = secrets.token_bytes(16) + (int(time.time()) + CHALLENGE_TTL_S).to_bytes(8, "big")
    return _b64url(head + _challenge_mac(purpose, head))


def _challenge_head(challenge: str, purpose: str) -> bytes | None:
    raw = _unb64url(challenge)
    if raw is None or len(raw) != 40 or _b64url(raw) != challenge:  # one spelling per challenge
        return None
    head = raw[:24]
    if not hmac.compare_digest(raw[24:], _challenge_mac(purpose, head)):
        return None
    if int.from_bytes(head[16:], "big") <= time.time() or head in _spent:
        return None
    return head


def challenge_ok(challenge: str, purpose: str) -> bool:
    """Issued by this relay for this purpose, not expired, not spent. Spends nothing."""
    return _challenge_head(challenge, purpose) is not None


def spend_challenge(challenge: str, purpose: str) -> bool:
    """True once for a good challenge, False from then on. Call it only when what the challenge
    protected has verified: a failed attempt must not burn it."""
    head = _challenge_head(challenge, purpose)
    if head is None:
        return False
    now = time.time()
    for old in [spent for spent, expiry in _spent.items() if expiry <= now]:
        del _spent[old]
    _spent[head] = int.from_bytes(head[16:], "big")
    return True


def nonce_hash(nonce: str) -> str:
    """What the app hands Apple or Google as the nonce: lowercase hex of SHA-256 over the UTF-8
    bytes of the challenge string exactly as this relay sent it."""
    return hashlib.sha256(nonce.encode("utf-8", "surrogatepass")).hexdigest()


# --------------------------------------------------------------- Apple and Google key sets

JWKS_MAX_BYTES, JWKS_TIMEOUT_S = 64 * 1024, 5
JWKS_FRESH_S, JWKS_KEEP_S = 6 * 3600.0, 24 * 3600.0  # refetched after 6 h; without a new one, trusted 24 h
JWKS_GAP_OK_S, JWKS_GAP_FAILED_S = 300.0, 15.0  # between two fetches: after one that worked, after one that failed
MIN_RSA_BITS = 2048


class ProviderUnavailable(Exception):
    """No usable key set for this provider right now: 503 `provider_unavailable`."""


def _fetch_keys(url: str) -> dict[str, rsa.RSAPublicKey]:
    """Blocking. The provider's RSA keys of 2048 bits and more, by `kid`. Raises without any."""
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    context = ssl.create_default_context(cafile=certifi.where())
    with urllib.request.urlopen(request, timeout=JWKS_TIMEOUT_S, context=context) as reply:
        body = reply.read(JWKS_MAX_BYTES + 1)
    if len(body) > JWKS_MAX_BYTES:
        raise ValueError("the key set is larger than 64 KiB")
    keys = {}
    for jwk in json.loads(body)["keys"]:
        try:
            if jwk["kty"] != "RSA" or jwk.get("use", "sig") != "sig" or not isinstance(jwk["kid"], str):
                continue
            n, e = (int.from_bytes(_unb64url(jwk[name]), "big") for name in ("n", "e"))
            key = rsa.RSAPublicNumbers(e, n).public_key()
        except (KeyError, TypeError, ValueError, AttributeError):
            continue  # one malformed entry does not cost the others
        if key.key_size >= MIN_RSA_BITS:
            keys[jwk["kid"]] = key
    if not keys:
        raise ValueError("the key set holds no usable key")
    return keys


@dataclass
class KeySet:
    """One provider's signing keys: fetched when needed, kept in memory, replaced as a whole."""

    keys: dict[str, rsa.RSAPublicKey] = field(default_factory=dict)
    fetched_at: float = -math.inf  # time.monotonic() of the last fetch that worked
    tried_at: float = -math.inf  # and of the last fetch at all
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)  # one fetch at a time

    async def key(self, url: str, kid: str) -> rsa.RSAPublicKey | None:
        """The key with this id, None when the provider has none. Raises ProviderUnavailable."""
        if kid not in self.keys or time.monotonic() - self.fetched_at > JWKS_FRESH_S:
            async with self.lock:
                await self._fetch(url)
        if time.monotonic() - self.fetched_at > JWKS_KEEP_S:
            raise ProviderUnavailable
        return self.keys.get(kid)

    async def _fetch(self, url: str) -> None:
        # An unknown `kid` costs the provider nothing: whoever asks inside the gap gets the set
        # as it is. So does whoever waited for the lock while someone else fetched.
        now = time.monotonic()
        gap = JWKS_GAP_OK_S if self.tried_at == self.fetched_at else JWKS_GAP_FAILED_S
        if now - self.tried_at < gap:
            return
        self.tried_at = now
        try:
            self.keys = await asyncio.to_thread(_fetch_keys, url)
            self.fetched_at = now
        except Exception as error:  # network, TLS, size, JSON: the previous set stays, up to JWKS_KEEP_S
            log.warning("key set not fetched from %s: %s", url, type(error).__name__)


_ISSUERS = {
    "apple": ("https://appleid.apple.com",),
    "google": ("https://accounts.google.com", "accounts.google.com"),
}
_key_sets = {provider: KeySet() for provider in _ISSUERS}


def provider_audience(provider: str) -> str:
    """The `aud` this relay accepts from 'apple' or 'google'. Empty: that sign-in is off."""
    return config.APPLE_BUNDLE_ID if provider == "apple" else config.GOOGLE_CLIENT_ID


# ------------------------------------------------------------------------------ ID tokens

MAX_ID_TOKEN = 8 * 1024


class TokenRefused(Exception):
    """An ID token this relay does not accept. `code` is the API's: invalid_token | nonce_invalid."""

    def __init__(self, code: str) -> None:
        super().__init__(code)
        self.code = code


@dataclass(frozen=True)
class Identity:
    provider: str
    subject: str  # the provider's stable user id
    email: str | None  # only an address the provider says it verified
    name: str | None  # the `name` claim (Google). Apple's token carries none.


def _json_object(part: str) -> dict | None:
    raw = _unb64url(part)
    try:
        value = json.loads(raw) if raw is not None else None
    except (ValueError, RecursionError):
        return None
    return value if isinstance(value, dict) else None


def _not_expired(exp) -> bool:
    if isinstance(exp, bool) or not isinstance(exp, (int, float)):
        return False
    if isinstance(exp, float) and not math.isfinite(exp):
        return False
    return exp + 60 > time.time()  # 60 s of leeway for the clocks


async def verify_id_token(provider: str, token: str, nonce: str) -> Identity:
    """Check an Apple or Google ID token and spend the nonce it was asked for.

    The order matters: nothing in the token is believed before the signature, and the nonce is
    spent last, once everything else has held. Raises TokenRefused or ProviderUnavailable.
    """
    invalid = TokenRefused("invalid_token")
    audience = provider_audience(provider)
    if not audience or len(token) > MAX_ID_TOKEN:
        raise invalid
    parts = token.split(".")
    if len(parts) != 3:
        raise invalid
    header, signature = _json_object(parts[0]), _unb64url(parts[2])
    if header is None or not signature or _unb64url(parts[1]) is None:
        raise invalid
    # RS256 and nothing else: no "none", no HMAC keyed with the public key. A key named by the
    # token itself (jwk, jku, x5c, x5u) is never read: only `kid`, looked up in the provider's set.
    if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str) or "crit" in header:
        raise invalid
    url = config.APPLE_JWKS_URL if provider == "apple" else config.GOOGLE_JWKS_URL
    key = await _key_sets[provider].key(url, header["kid"])
    if key is None:
        raise invalid
    try:
        key.verify(signature, f"{parts[0]}.{parts[1]}".encode("ascii"), padding.PKCS1v15(), hashes.SHA256())
    except InvalidSignature:
        raise invalid from None
    claims = _json_object(parts[1])
    if claims is None or claims.get("iss") not in _ISSUERS[provider]:
        raise invalid
    if not isinstance(claims.get("aud"), str) or claims["aud"] != audience:  # a list of audiences is refused
        raise invalid
    if not _not_expired(claims.get("exp")):
        raise invalid
    subject = claims.get("sub")
    if not isinstance(subject, str) or not subject:
        raise invalid
    claim = claims.get("nonce")
    if not isinstance(claim, str) or not hmac.compare_digest(claim.encode("utf-8", "surrogatepass"),
                                                             nonce_hash(nonce).encode()):
        raise TokenRefused("nonce_invalid")
    if not spend_challenge(nonce, "signin"):
        raise TokenRefused("nonce_invalid")
    verified = claims.get("email_verified")  # Apple sends the string, Google the boolean
    email = claims.get("email") if verified is True or verified == "true" else None
    name = claims.get("name")
    return Identity(provider, subject, clean_email(email) if isinstance(email, str) else None,
                    clean_name(name) if isinstance(name, str) else None)


# -------------------------------------------------------------------------------- passkeys
#
# WebAuthn without attestation and without CBOR: the page sends what the browser hands it
# (getPublicKey() = SubjectPublicKeyInfo DER, getPublicKeyAlgorithm(), getAuthenticatorData()),
# so the only binary layout read here is the fixed head of the authenticator data:
# 32 bytes SHA-256(rp id) | 1 byte flags | 4 bytes counter | [16 bytes AAGUID | 2 bytes length | credential id | key]

PASSKEY_TIMEOUT_MS = 120_000
MAX_PASSKEYS = 10
ES256, RS256 = -7, -257  # COSE algorithm numbers
_UP, _UV, _AT = 0x01, 0x04, 0x40  # flags: user present, user verified, credential data attached
_ORIGIN = re.compile(r"(https?)://([a-z0-9.-]+|\[[0-9a-f:.]+\])(?::([0-9]{1,5}))?")


class PasskeyRefused(Exception):
    """A passkey registration or assertion that does not verify. Why is never told: 401 `passkey_invalid`."""


def _origin(text: object) -> tuple[str, str] | None:
    """An origin as a browser writes it, `scheme://host[:port]`, as (the same in one spelling, its host)."""
    match = _ORIGIN.fullmatch(text.lower()) if isinstance(text, str) and len(text) <= 100 else None
    if match is None:
        return None
    scheme, name, port = match.groups()
    default = "80" if scheme == "http" else "443"
    return f"{scheme}://{name}" + (f":{int(port)}" if port and str(int(port)) != default else ""), name


def public_origin() -> str:
    """PUBLIC_URL without its path: where links for the phone point, and the one address besides
    http://localhost where passkeys work. Never taken from the request: behind the Rust relay
    its address and scheme say nothing."""
    parts = urlsplit(config.PUBLIC_URL)
    origin = _origin(f"{parts.scheme}://{parts.netloc}")
    return origin[0] if origin else config.PUBLIC_URL.rstrip("/")


def shown_origin(origin: object) -> str | None:
    """An Origin header that is safe to repeat in a sentence, else None."""
    parsed = _origin(origin)
    return parsed[0] if parsed else None


def passkey_rp_id(origin: object) -> str | None:
    """The relying-party id (the host) for an origin where passkeys are allowed: the origin of
    PUBLIC_URL, and http://localhost on any port. None: not allowed. A passkey belongs to one
    host, so the list is this short."""
    parsed = _origin(origin)
    if parsed is None:
        return None
    canonical, name = parsed
    return name if canonical == public_origin() or (canonical.startswith("http://") and name == "localhost") else None


def user_handle(user_id: UUID) -> str:
    """The user id as a passkey carries it (user.id of WebAuthn): the 16 bytes, base64url."""
    return _b64url(user_id.bytes)


@dataclass(frozen=True)
class ClientData:
    """What the browser signed over (clientDataJSON), once its type, challenge and origin held."""

    raw: bytes
    challenge: str  # a valid, unspent challenge of the wanted purpose: the caller spends it last
    rp_id: str


def passkey_client_data(encoded: str, kind: str, purpose: str) -> ClientData:
    """kind: webauthn.create | webauthn.get. Raises PasskeyRefused."""
    raw = _unb64url(encoded)
    try:
        data = json.loads(raw) if raw else None
    except (ValueError, RecursionError):
        data = None
    if not isinstance(data, dict) or data.get("type") != kind:
        raise PasskeyRefused
    challenge, rp_id = data.get("challenge"), passkey_rp_id(data.get("origin"))
    if not isinstance(challenge, str) or not challenge_ok(challenge, purpose) or rp_id is None:
        raise PasskeyRefused
    return ClientData(raw, challenge, rp_id)


def _authenticator_data(encoded: str, rp_id: str, flags: int) -> bytes:
    data = _unb64url(encoded)
    if data is None or len(data) < 37 or not hmac.compare_digest(data[:32], hashlib.sha256(rp_id.encode()).digest()):
        raise PasskeyRefused
    if data[32] & flags != flags:
        raise PasskeyRefused
    return data


def _load_key(der: bytes | None, alg: int):
    """P-256 for ES256, RSA of 2048 bits and more for RS256. Anything else: None."""
    try:
        key = serialization.load_der_public_key(der or b"")
    except Exception:  # cryptography raises ValueError, TypeError or UnsupportedAlgorithm here
        return None
    if alg == ES256 and isinstance(key, ec.EllipticCurvePublicKey) and isinstance(key.curve, ec.SECP256R1):
        return key
    if alg == RS256 and isinstance(key, rsa.RSAPublicKey) and key.key_size >= MIN_RSA_BITS:
        return key
    return None


@dataclass(frozen=True)
class NewPasskey:
    challenge: str  # to spend, once the row may be written
    rp_id: str
    public_key: bytes  # SubjectPublicKeyInfo, DER
    alg: int
    sign_count: int


def new_passkey(user_id: UUID, credential_id: str, client_data_json: str, authenticator_data: str,
                public_key: str, alg: int) -> NewPasskey:
    """Check what navigator.credentials.create() returned for a challenge this relay gave this
    user. Spends nothing. Raises PasskeyRefused."""
    client = passkey_client_data(client_data_json, "webauthn.create", f"register:{user_id.hex}")
    data = _authenticator_data(authenticator_data, client.rp_id, _UP | _UV | _AT)
    # The credential the authenticator made is the one being registered: its id is inside the data.
    length = int.from_bytes(data[53:55], "big")
    if len(data) < 55 or not credential_id or _b64url(data[55:55 + length]) != credential_id:
        raise PasskeyRefused
    key = _load_key(_unb64url(public_key), alg)
    if key is None:
        raise PasskeyRefused
    der = key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return NewPasskey(client.challenge, client.rp_id, der, alg, int.from_bytes(data[33:37], "big"))


def passkey_assertion(stored: dict | None, client: ClientData, authenticator_data: str, signature: str,
                      user_handle: str | None) -> int:
    """Check what navigator.credentials.get() returned against the stored passkey (None: there is
    no such credential). Returns the new counter. Spends nothing. Raises PasskeyRefused."""
    if stored is None or stored["rp_id"] != client.rp_id:  # a passkey works at the host it was made for
        raise PasskeyRefused
    data = _authenticator_data(authenticator_data, client.rp_id, _UP | _UV)
    key, proof = _load_key(bytes(stored["public_key"]), stored["alg"]), _unb64url(signature)
    if key is None or not proof:
        raise PasskeyRefused
    signed = data + hashlib.sha256(client.raw).digest()
    try:
        if stored["alg"] == ES256:
            key.verify(proof, signed, ec.ECDSA(hashes.SHA256()))
        else:
            key.verify(proof, signed, padding.PKCS1v15(), hashes.SHA256())
    except InvalidSignature:
        raise PasskeyRefused from None
    # A counter that does not grow is a copy of the authenticator, or a replay. Passkeys that
    # sync (iCloud Keychain) do not count at all: zero, always.
    count = int.from_bytes(data[33:37], "big")
    if (count or stored["sign_count"]) and count <= stored["sign_count"]:
        raise PasskeyRefused
    if user_handle is not None and _unb64url(user_handle) != stored["user_id"].bytes:
        raise PasskeyRefused
    return count


# ------------------------------------------------------------------------------- app codes

APP_CODE_TTL_S, APP_CODE_PKCE_TTL_S = 120, 60  # the QR code on the page; the app's web sign-in sheet


def new_app_code() -> str:
    """A one-time code that carries a sign-in to the app: 43 characters, 256 bits. Case matters:
    hash it as it is, never through normalize_code."""
    return secrets.token_urlsafe(32)


def pkce_challenge_ok(challenge: str) -> bool:
    """A PKCE S256 challenge: the base64url of 32 bytes, 43 characters."""
    raw = _unb64url(challenge)
    return raw is not None and len(raw) == 32 and _b64url(raw) == challenge


def pkce_ok(verifier: str | None, challenge: str | None) -> bool:
    """RFC 7636, S256: base64url(SHA-256(verifier)) is the challenge the code was made for.
    A code made without a challenge (the QR code) needs no verifier."""
    if challenge is None:
        return True
    if verifier is None:
        return False
    made = _b64url(hashlib.sha256(verifier.encode("utf-8", "surrogatepass")).digest())
    return hmac.compare_digest(made.encode(), challenge.encode())
