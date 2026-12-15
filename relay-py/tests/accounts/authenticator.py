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

    `Authenticator.create` uses it on the user id that the relay puts in its options, and keeps the bytes as the user
    handle: the id of the owner, which a passkey carries with it. It is the way back from `b64url` in `helpers.py`. The
    relay has a stricter one in `app/signin/encoding.py`, which the device does not borrow: the two sides of a passkey
    share no code.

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

        `with_passkey` and several tests of `test_passkeys.py` make a device this way, before the relay hears of it. The
        passkey then comes to life in two steps: `create` writes its registration, and every later `get` writes one
        sign-in. Until `create` has run, the device does not know whose passkey it carries.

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

        `create` and `get` put it in the bodies they write, and the relay finds the passkey in its table by this text.
        The tests read it for the same reason: `passkey_row` looks for the row with it, and the address of the route
        that removes a passkey ends with it. `test_log.py` also gives it to `secret`, so that the log is searched for
        it.

        Returns:
            str: base64url.
        """
        return b64url(self.id)

    @property
    def alg(self) -> int:
        """Give the COSE number of the key's algorithm.

        COSE is the standard that gives each algorithm its number. `sign` chooses the kind of signature by it, and
        `create` sends it along as `public_key_alg`. The relay keeps the number in the row of the passkey, and
        `passkey_assertion` checks every later signature accordingly.

        Returns:
            int: -7 (ES256) or -257 (RS256).
        """
        return -7 if isinstance(self.key, ec.EllipticCurvePrivateKey) else -257

    def sign(self, message: bytes) -> bytes:
        """Sign with the device's key, over SHA-256.

        Only `get` needs it, on the device itself or on the one that a test names as `signer`: that is how the signature
        of a wrong key comes about. A registration is not signed, because the relay does not ask who built the device.
        On the other side `passkey_assertion` checks the signature with the public key that the relay has stored.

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

        This comes first in `create` and in `get`, with the challenge (a random text to be signed) that the relay has
        just given out. In the relay `passkey_client_data` opens it before any other part of the passkey, and wants the
        type, the challenge and the origin, the address of the page, to be right. A test gets one of the three wrong
        here, through the `wrong` arguments of the two methods.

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

        `create` calls it with a credential id to attach, `get` without one, each time right after `client_data`. The
        relay reads the bytes back by their position: `_authenticator_data` looks at the host and the flags,
        `new_passkey` at the id that is attached. The key at the end is only a placeholder, since the relay takes the
        public key from a field of its own. One test calls it directly, to have good data that it can cut short.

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

        A passkey is made in three steps, and this is the middle one: `register_challenge` has fetched the options, and
        `send_passkey` takes the body to the relay. There `new_passkey` checks what the device says, and
        `insert_passkey` writes the row. Each call overwrites the user handle, so a device that is offered to a second
        account answers for that one from then on.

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

        `passkey_challenge` has fetched the options before, and `passkey_login` sends what comes out. Inside, the order
        is that of a real device: the client data, the authenticator data, then the signature over both. A test can
        change something after that last step, and the relay has to notice. The device counts even when the relay then
        refuses, so it may be ahead of the row in the database.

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

    Two requests add a passkey: this is the first, `send_passkey` the second. Where all is well the tests go through
    `register_challenge`, which calls this and checks the reply. Where the relay has to say no they call it themselves
    and give the reply to `refused`. In `me.py` the route of the same name looks at the address of the page first, then
    at the password, and makes a challenge last.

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

    Every passkey that is really added starts here: `with_passkey` calls it, then `Authenticator.create`, then
    `send_passkey`. The challenge works for this one user and for ten minutes, and only a registration that verifies
    uses it up. It goes to `secret` on the way, so the search of the log at the end covers it.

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

    The device has written the body before, for the options of `register_challenge`. In the relay `add_passkey` checks
    it, then spends the challenge, then lets `store.passkeys.insert_passkey` write the row. The tests that spoil a part
    of the body send it this way too, and read in the reply how far it got.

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

    Tests about what happens once a passkey is there begin with this: signing in, the counter, a reset, the removal. It
    goes the whole way through the relay, one request after the other: `signup` if no user is given,
    `register_challenge`, `Authenticator.create`, `send_passkey`. When it returns, the device and the row in the
    database agree on the counter, and the next `Authenticator.get` goes on from there.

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

    Every sign-in with a passkey starts with this request. `Authenticator.get` signs the challenge next, and
    `passkey_login` brings the result back. The relay writes nothing down when it gives one out: it knows its own
    challenge again by the MAC, a checksum made with the relay's secret. Only a sign-in that verifies spends it, so one
    challenge serves a test for many failed tries.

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

    This is the last step, after `passkey_challenge` and `Authenticator.get`. In the relay the route of the same name
    checks the signature against the stored passkey, then spends the challenge, and then `passkey_used` moves the
    counter in the database. The test hands the reply to `signed_in` when the body was good, and to `refused` when it
    was spoilt.

    Args:
        client (TestClient): The relay, in process.
        body (dict): What `Authenticator.get` made.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(PASSKEY_LOGIN, json=body)
