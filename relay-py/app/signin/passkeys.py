"""Passkeys: checking what a browser returns when one is made, and when one signs in.

WebAuthn without attestation and without CBOR: the page sends what the browser hands it
(getPublicKey() = SubjectPublicKeyInfo DER, getPublicKeyAlgorithm(), getAuthenticatorData()),
so the only binary layout read here is the fixed head of the authenticator data:
32 bytes SHA-256(rp id) | 1 byte flags | 4 bytes counter | [16 bytes AAGUID | 2 bytes length | credential id | key]
"""

from __future__ import annotations

import hashlib
import hmac
import json
import re
from dataclasses import dataclass
from urllib.parse import urlsplit
from uuid import UUID

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding, rsa

from .. import config
from .challenges import challenge_ok
from .encoding import b64url, unb64url
from .id_tokens import MIN_RSA_BITS

PASSKEY_TIMEOUT_MS = 120_000
MAX_PASSKEYS = 10
ES256, RS256 = -7, -257  # COSE algorithm numbers
_UP, _UV, _AT = 0x01, 0x04, 0x40  # flags: user present, user verified, credential data attached
_ORIGIN = re.compile(r"(https?)://([a-z0-9.-]+|\[[0-9a-f:.]+\])(?::([0-9]{1,5}))?")


class PasskeyRefused(Exception):
    """A passkey registration or assertion that does not verify. Why is never told: 401 `passkey_invalid`."""


def _origin(text: object) -> tuple[str, str] | None:
    """Read an origin as a browser writes it, `scheme://host[:port]`.

    `public_origin`, `shown_origin` and `passkey_rp_id` all read an origin through this, from `PUBLIC_URL`, from the
    `Origin` header of a request, or from the client data that a browser signed. One spelling for each origin lets them
    compare with `==`, so a default port or upper case changes nothing.

    Args:
        text (object): What came, of any type.

    Returns:
        tuple[str, str] | None: The origin in one spelling (lower case, no default port) and its host. None: it is
            not an origin.
    """
    match = _ORIGIN.fullmatch(text.lower()) if isinstance(text, str) and len(text) <= 100 else None
    if match is None:
        return None
    scheme, name, port = match.groups()
    default = "80" if scheme == "http" else "443"
    return f"{scheme}://{name}" + (f":{int(port)}" if port and str(int(port)) != default else ""), name


def public_origin() -> str:
    """Return PUBLIC_URL without its path.

    It is where links for the phone point, and the one address besides http://localhost where passkeys work. Never
    taken from the request: behind the Rust relay its address and scheme say nothing.

    `passkey_rp_id` compares every origin with it, `passkey_host` names it in its refusal, and `app_code` builds the
    link behind the QR code from it. `app.account` and `app.pair` take `PUBLIC_URL` for their links as well, so every
    way a phone is sent to the relay leads to the same address.

    Returns:
        str: `scheme://host[:port]`, or PUBLIC_URL itself when no origin can be read in it.
    """
    parts = urlsplit(config.PUBLIC_URL)
    origin = _origin(f"{parts.scheme}://{parts.netloc}")
    return origin[0] if origin else config.PUBLIC_URL.rstrip("/")


def shown_origin(origin: object) -> str | None:
    """Make an Origin header safe to repeat in a sentence.

    Only `passkey_host` calls this, when it refuses a page, to write the page's address into the sentence that names the
    setting to change. What a browser sends as `Origin` is not trusted text, so only what reads as an origin is
    repeated: `test_passkeys_work_at_public_url_and_at_localhost_and_nowhere_else` checks that a header with a script in
    it is not.

    Args:
        origin (object): The header as it came, None without one.

    Returns:
        str | None: The origin in one spelling. None: it is not one, do not repeat it.
    """
    parsed = _origin(origin)
    return parsed[0] if parsed else None


def passkey_rp_id(origin: object) -> str | None:
    """Find the relying-party id (the host) for an origin where passkeys are allowed.

    Allowed: the origin of PUBLIC_URL, and http://localhost on any port. A passkey belongs to one host, so the list
    is this short.

    `passkey_host` asks it with the `Origin` header of a request, and `passkey_client_data` with the origin that the
    browser signed into its client data, so the page that asks and the page that signs must be at the same allowed
    address. Because `public_origin` is read at every call, a test can move `PUBLIC_URL` with `monkeypatch`.

    Args:
        origin (object): The Origin header, or the origin in clientDataJSON, as it came.

    Returns:
        str | None: The host. None: not allowed.
    """
    parsed = _origin(origin)
    if parsed is None:
        return None
    canonical, name = parsed
    return name if canonical == public_origin() or (canonical.startswith("http://") and name == "localhost") else None


def user_handle(user_id: UUID) -> str:
    """Write a user id as a passkey carries it (user.id of WebAuthn).

    `new_passkey_options` puts it into the options as the user's id, and the browser stores it in the passkey. When the
    passkey signs in later, the browser sends it back as `user_handle`, and `passkey_assertion` checks that it belongs
    to the owner of the stored passkey.

    Args:
        user_id (UUID): The user.

    Returns:
        str: Its 16 bytes, base64url.
    """
    return b64url(user_id.bytes)


@dataclass(frozen=True)
class ClientData:
    """What the browser says it was asked (clientDataJSON), once its type, challenge and origin held."""

    raw: bytes  # as it came: the passkey signs over its hash
    challenge: str  # a valid, unspent challenge of the wanted purpose: the caller spends it last
    rp_id: str


def passkey_client_data(encoded: str, kind: str, purpose: str) -> ClientData:
    """Read clientDataJSON and check its type, its challenge and its origin. Spends nothing.

    `passkey_login` calls this first, before any query, and `new_passkey` as its first check when a passkey is added.
    The type tells a registration from a sign-in, the challenge must be one of this relay's for the purpose, and the
    origin an allowed one; the `rp_id` found here is the host that the authenticator data must match next. The challenge
    is only looked at, through `challenge_ok`: the route spends it when everything else has held.

    Args:
        encoded (str): clientDataJSON, base64url.
        kind (str): webauthn.create | webauthn.get.
        purpose (str): What the challenge must have been made for (see challenges.new_challenge).

    Returns:
        ClientData: What held.

    Raises:
        PasskeyRefused: It is not a JSON object, or one of the three does not hold.
    """
    raw = unb64url(encoded)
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
    """Decode the authenticator data and check its fixed head: the host and the flags.

    `new_passkey` asks for the flags of a new passkey, with its credential data attached, and `passkey_assertion` for
    those of a sign-in. The first 32 bytes must be the hash of the host that the client data named, so a passkey made
    for another site does not pass; the flags demand that the person was present and verified, with a fingerprint, a
    face or the device's code.

    Args:
        encoded (str): The data, base64url.
        rp_id (str): The host it must have been made for.
        flags (int): The bits that must all be set.

    Returns:
        bytes: The whole of it, 37 bytes at least.

    Raises:
        PasskeyRefused: It is too short, for another host, or a flag is missing.
    """
    data = unb64url(encoded)
    if data is None or len(data) < 37 or not hmac.compare_digest(data[:32], hashlib.sha256(rp_id.encode()).digest()):
        raise PasskeyRefused
    if data[32] & flags != flags:
        raise PasskeyRefused
    return data


def _load_key(der: bytes | None, alg: int) -> ec.EllipticCurvePublicKey | rsa.RSAPublicKey | None:
    """Load a passkey's public key, if it is of a kind this relay accepts.

    `new_passkey` loads the key the browser sent, and `passkey_assertion` the one stored in `passkeys`, so a key is
    checked the same way when it comes in and when it is used. Any other kind of key gives None, and the caller refuses
    the passkey.

    Args:
        der (bytes | None): SubjectPublicKeyInfo. None: what came was not base64url.
        alg (int): The COSE number that came with it.

    Returns:
        ec.EllipticCurvePublicKey | rsa.RSAPublicKey | None: P-256 for ES256, RSA of 2048 bits and more for RS256.
            Anything else: None.
    """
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
    """A new passkey that has verified, ready for its row."""

    challenge: str  # to spend, once the row may be written
    rp_id: str
    public_key: bytes  # SubjectPublicKeyInfo, DER
    alg: int
    sign_count: int


def new_passkey(
    user_id: UUID, credential_id: str, client_data_json: str, authenticator_data: str, public_key: str, alg: int
) -> NewPasskey:
    """Check what navigator.credentials.create() returned for a challenge this relay gave this user. Spends nothing.

    In the relay only `add_passkey` calls this, after the name and the address of the page have passed. The checks
    follow the order of the data: the client data, the host and the flags, the credential id inside, then the key. What
    comes back holds the challenge for the route to spend, and the rest of the row that `insert_passkey` writes.

    Args:
        user_id (UUID): Who adds the passkey.
        credential_id (str): The id the browser reports, base64url.
        client_data_json (str): What the browser says it was asked, base64url.
        authenticator_data (str): What the authenticator says, base64url.
        public_key (str): The key, as SubjectPublicKeyInfo in base64url.
        alg (int): Its COSE number, ES256 or RS256.

    Returns:
        NewPasskey: What to store, and the challenge to spend first.

    Raises:
        PasskeyRefused: Something does not hold.
    """
    client = passkey_client_data(client_data_json, "webauthn.create", f"register:{user_id.hex}")
    data = _authenticator_data(authenticator_data, client.rp_id, _UP | _UV | _AT)
    # The credential the authenticator made is the one being registered: its id is inside the data.
    length = int.from_bytes(data[53:55], "big")
    if len(data) < 55 or not credential_id or b64url(data[55 : 55 + length]) != credential_id:
        raise PasskeyRefused
    key = _load_key(unb64url(public_key), alg)
    if key is None:
        raise PasskeyRefused
    der = key.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    return NewPasskey(client.challenge, client.rp_id, der, alg, int.from_bytes(data[33:37], "big"))


def passkey_assertion(
    stored: dict | None, client: ClientData, authenticator_data: str, signature: str, user_handle: str | None
) -> int:
    """Check what navigator.credentials.get() returned against the stored passkey. Spends nothing.

    `passkey_login` calls this between `passkey_client_data` and spending the challenge, with the row that
    `store.passkeys.passkey` has read. The signature covers the authenticator data and the hash of the client data, so
    neither can be swapped. The counter it returns goes to `passkey_used`, which writes it only if it still grows, in
    one statement.

    Args:
        stored (dict | None): The row of store.passkeys.passkey(). None: there is no such credential.
        client (ClientData): The client data, already checked.
        authenticator_data (str): What the authenticator says, base64url.
        signature (str): Its signature over that data and the hash of the client data, base64url.
        user_handle (str | None): The user id the passkey carries, when the browser gave it.

    Returns:
        int: The new counter, 0 for a passkey that does not count.

    Raises:
        PasskeyRefused: Something does not hold.
    """
    if stored is None or stored["rp_id"] != client.rp_id:  # a passkey works at the host it was made for
        raise PasskeyRefused
    data = _authenticator_data(authenticator_data, client.rp_id, _UP | _UV)
    key, proof = _load_key(bytes(stored["public_key"]), stored["alg"]), unb64url(signature)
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
    if user_handle is not None and unb64url(user_handle) != stored["user_id"].bytes:
        raise PasskeyRefused
    return count
