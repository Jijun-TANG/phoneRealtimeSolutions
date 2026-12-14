"""A passkey authenticator in software, and the passkey routes as functions.

Route numbers are those of BUILD_PLAN §6.5.
"""

import base64
import hashlib
import json
import re
import uuid
from types import SimpleNamespace

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding

from .helpers import DROP, b64url, secret, signup

PASSKEY_OPTIONS, PASSKEY_LOGIN = "/v1/auth/passkey/options", "/v1/auth/passkey/login"
NEW_PASSKEY, MY_PASSKEYS = "/v1/me/passkeys/options", "/v1/me/passkeys"
LOCAL = "http://localhost:8000"  # where the browser on the Mac has the page
UP, UV, AT = 0x01, 0x04, 0x40  # authenticator flags: user present, user verified, credential data attached
SPKI = (serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)


def unb64url(text: str) -> bytes:
    """Read base64url that comes without padding.

    Args:
        text (str): What the relay sent.

    Returns:
        bytes: What it stands for.
    """
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class Authenticator:
    """A passkey authenticator in software.

    It builds what the browser and Touch ID give the page, with a real key and a real signature, so
    that a test can get exactly one thing wrong.
    """

    def __init__(self, origin: str = LOCAL, key=None, counts: bool = True) -> None:
        """Make a device with one credential that no relay knows yet.

        Args:
            origin (str): Where its browser has the page open.
            key (ec.EllipticCurvePrivateKey | rsa.RSAPrivateKey | None): Its private key, None for a new P-256 one.
            counts (bool): False for a passkey that syncs (iCloud Keychain): its counter stays at zero.
        """
        self.origin, self.key, self.counts = origin, key or ec.generate_private_key(ec.SECP256R1()), counts
        self.id, self.count, self.user_handle = uuid.uuid4().bytes + uuid.uuid4().bytes, 0, None

    @property
    def credential_id(self) -> str:
        """Give the credential id as the API spells it.

        Returns:
            str: base64url.
        """
        return b64url(self.id)

    @property
    def alg(self) -> int:
        """Give the COSE number of the key's algorithm.

        Returns:
            int: -7 (ES256) or -257 (RS256).
        """
        return -7 if isinstance(self.key, ec.EllipticCurvePrivateKey) else -257

    def sign(self, message: bytes) -> bytes:
        """Sign with the device's key, over SHA-256.

        Args:
            message (bytes): The authenticator data, then the hash of the client data.

        Returns:
            bytes: An ECDSA signature for a P-256 key, PKCS #1 v1.5 for an RSA key.
        """
        if self.alg == -7:
            return self.key.sign(message, ec.ECDSA(hashes.SHA256()))
        return self.key.sign(message, padding.PKCS1v15(), hashes.SHA256())

    def client_data(self, kind: str, challenge: str, origin: str | None) -> bytes:
        """Write clientDataJSON, the browser's part of what is signed.

        Args:
            kind (str): `webauthn.create` or `webauthn.get`.
            challenge (str): The relay's challenge, as it came.
            origin (str | None): Where the page is, None for the device's own.

        Returns:
            bytes: The JSON.
        """
        return json.dumps(
            {"type": kind, "challenge": challenge, "origin": origin or self.origin, "crossOrigin": False},
            separators=(",", ":"),
        ).encode()

    def data(self, flags: int, rp_id: str | None, count: int | None, attested: bytes | None = None) -> bytes:
        """Write the authenticator data, the device's part of what is signed.

        Args:
            flags (int): UP, UV and AT, those that hold.
            rp_id (str | None): The host whose hash goes in, None for the host of the device's origin.
            count (int | None): The counter to show, None for the device's own.
            attested (bytes | None): The credential id to attach when one is made. None at a sign-in.

        Returns:
            bytes: The layout at the top of app/signin/passkeys.py.
        """
        rp_id = rp_id or re.fullmatch(r"https?://([^:/]+)(:\d+)?", self.origin)[1]
        head = (
            hashlib.sha256(rp_id.encode()).digest()
            + bytes([flags])
            + (self.count if count is None else count).to_bytes(4, "big")
        )
        if attested is None:
            return head
        return head + bytes(16) + len(attested).to_bytes(2, "big") + attested + b"\xa5 the COSE key: not read"

    def create(self, options: dict, name: str = "Touch ID", **wrong) -> dict:
        """Make the passkey: the body of route 17 for the options of route 16.

        The device remembers the user handle for later sign-ins, and its counter starts again.

        Args:
            options (dict): What route 16 answered.
            name (str): What the user calls the passkey.
            **wrong (object): Replaces one part: type, challenge, origin, rp_id, flags, inner_id,
                authenticator_data, public_key, alg, id.

        Returns:
            dict: The JSON body.
        """
        self.user_handle, self.count = unb64url(options["user"]["id"]), int(self.counts)
        client = self.client_data(
            wrong.get("type", "webauthn.create"), wrong.get("challenge", options["challenge"]), wrong.get("origin")
        )
        data = self.data(wrong.get("flags", UP | UV | AT), wrong.get("rp_id"), None, wrong.get("inner_id", self.id))
        return {
            "name": name,
            "id": wrong.get("id", self.credential_id),
            "client_data_json": b64url(client),
            "authenticator_data": b64url(wrong.get("authenticator_data", data)),
            "public_key": b64url(wrong.get("public_key", self.key.public_key().public_bytes(*SPKI))),
            "public_key_alg": wrong.get("alg", self.alg),
        }

    def get(self, options: dict, **wrong) -> dict:
        """Sign in with the passkey: the body of route 9 for the options of route 8.

        Every call moves the counter, as a real device does, when this one counts.

        Args:
            options (dict): What route 8 answered.
            **wrong (object): Replaces one part: type, challenge, origin, rp_id, flags, count, signer,
                signature (a function of the right one), after_signing (a function of the authenticator
                data), user_handle, id.

        Returns:
            dict: The JSON body. With `user_handle=DROP` it has no such field.
        """
        self.count += int(self.counts)
        client = self.client_data(
            wrong.get("type", "webauthn.get"), wrong.get("challenge", options["challenge"]), wrong.get("origin")
        )
        data = self.data(wrong.get("flags", UP | UV), wrong.get("rp_id"), wrong.get("count"))
        signature = wrong.get("signer", self).sign(data + hashlib.sha256(client).digest())
        body = {
            "id": wrong.get("id", self.credential_id),
            "client_data_json": b64url(client),
            "authenticator_data": b64url(wrong.get("after_signing", bytes)(data)),
            "signature": b64url(wrong.get("signature", bytes)(signature)),
        }
        handle = wrong.get("user_handle", self.user_handle)
        return body if handle is DROP else body | {"user_handle": handle if handle is None else b64url(handle)}


def new_passkey_options(client, user, *, origin: str | None = LOCAL, password: str | None = None):
    """Ask route 16 for what a new passkey is made from.

    Args:
        client (TestClient): The relay, in process.
        user (SimpleNamespace): Its `headers` and `password` are used.
        origin (str | None): Where the page is open, None to send no Origin header.
        password (str | None): The password to give, None for the user's own.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(
        NEW_PASSKEY,
        json={"current_password": user.password if password is None else password},
        headers=user.headers | ({"Origin": origin} if origin else {}),
    )


def register_challenge(client, user) -> dict:
    """Get the options of route 16, for a user who gives the right password.

    Args:
        client (TestClient): The relay, in process.
        user (SimpleNamespace): An account with a password.

    Returns:
        dict: The options, for `Authenticator.create`.
    """
    options = new_passkey_options(client, user)
    assert options.status_code == 200, options.text
    secret(options.json()["challenge"])
    return options.json()


def send_passkey(client, user, body: dict, origin: str | None = LOCAL):
    """Offer a new passkey to route 17.

    Args:
        client (TestClient): The relay, in process.
        user (SimpleNamespace): The account that is to have it: its `headers` are used.
        body (dict): What `Authenticator.create` made.
        origin (str | None): Where the page is open, None to send no Origin header.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(MY_PASSKEYS, json=body, headers=user.headers | ({"Origin": origin} if origin else {}))


def with_passkey(client, user=None, **device) -> tuple[SimpleNamespace, Authenticator]:
    """Give a user a passkey on an authenticator of its own.

    Args:
        client (TestClient): The relay, in process.
        user (SimpleNamespace | None): The account, None to sign a new one up.
        **device (object): How the `Authenticator` is made: origin, key, counts.

    Returns:
        tuple[SimpleNamespace, Authenticator]: The user, and the device that can sign it in.
    """
    user, key = user or signup(client), Authenticator(**device)
    added = send_passkey(client, user, key.create(register_challenge(client, user)), key.origin)
    assert added.status_code == 201, added.text
    return user, key


def passkey_challenge(client, origin: str = LOCAL) -> dict:
    """Get the options of route 8, which anybody can ask for.

    Args:
        client (TestClient): The relay, in process.
        origin (str): Where the page is open.

    Returns:
        dict: The options, for `Authenticator.get`.
    """
    options = client.post(PASSKEY_OPTIONS, headers={"Origin": origin})
    assert options.status_code == 200, options.text
    secret(options.json()["challenge"])
    return options.json()


def passkey_login(client, body: dict):
    """Sign in with a passkey at route 9.

    Args:
        client (TestClient): The relay, in process.
        body (dict): What `Authenticator.get` made.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(PASSKEY_LOGIN, json=body)
