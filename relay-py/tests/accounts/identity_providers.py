"""A stand-in for Apple and Google: a key-set server on 127.0.0.1, and ID tokens signed here.

The RSA keys are made when this module is imported. The fixtures that switch the two providers on
are in conftest.py. Route numbers are those of BUILD_PLAN §6.5.
"""

import json
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa

from app import signin

from .helpers import DROP, b64url, new_email, secret

KEY, OTHER_KEY = (rsa.generate_private_key(65537, 2048) for _ in range(2))
SMALL_KEY = rsa.generate_private_key(65537, 1024)
ISSUER = {"apple": "https://appleid.apple.com", "google": "https://accounts.google.com"}
AUDIENCE = {"apple": "com.example.AskRelay", "google": "1234567890-abcdef0123456789.apps.googleusercontent.com"}
TOKEN_FIELD = {"apple": "identity_token", "google": "id_token"}


class KeyServer:
    """Answers at the key-set URLs of Apple and Google."""

    def __init__(self) -> None:
        """Start on a free port, with no key to serve yet."""
        self.keys: dict[str, list[dict]] = {}
        self.hits: dict[str, int] = {"apple": 0, "google": 0}
        self.down = False
        self.body: bytes | None = None  # served instead of the key set
        server = self

        class Handler(BaseHTTPRequestHandler):
            """One request for a key set."""

            def do_GET(self) -> None:
                """Count the visit, then answer it: 503 when down, else `body` when it is set, else the keys."""
                provider = self.path.strip("/")
                server.hits[provider] += 1
                if server.down:
                    self.send_error(503)
                    return
                body = server.body if server.body is not None else json.dumps({"keys": server.keys[provider]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args) -> None:
                """Print nothing: the requests would fill the test output.

                Args:
                    *args (object): What http.server wanted to print.
                """
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def url(self, provider: str) -> str:
        """Say where a provider's key set is.

        Args:
            provider (str): `apple` or `google`.

        Returns:
            str: The address to configure in place of the real one.
        """
        return f"http://127.0.0.1:{self.httpd.server_port}/{provider}"


def jwk(key, kid: str) -> dict:
    """Write the public half of a key as an entry of a key set.

    Args:
        key (rsa.RSAPrivateKey): The provider's signing key.
        kid (str): The id that tokens name it by.

    Returns:
        dict: The JWK.
    """
    numbers = key.public_key().public_numbers()
    as_bytes = lambda n: n.to_bytes((n.bit_length() + 7) // 8, "big")  # noqa: E731
    return {
        "kty": "RSA",
        "use": "sig",
        "alg": "RS256",
        "kid": kid,
        "n": b64url(as_bytes(numbers.n)),
        "e": b64url(as_bytes(numbers.e)),
    }


def fresh_nonce(client) -> str:
    """Get a nonce from route 2, as every Apple or Google sign-in starts.

    Args:
        client (TestClient): The relay, in process.

    Returns:
        str: Good once, for ten minutes.
    """
    return secret(client.post("/v1/auth/challenge").json()["nonce"])


def make_claims(provider: str, challenge: str, /, **changes) -> dict:
    """Write what Apple or Google would sign for a sign-in asked with this relay's challenge.

    Args:
        provider (str): `apple` or `google`.
        challenge (str): The nonce of route 2. The claim holds its hash.
        **changes (object): Claims to replace or to add. DROP leaves one out.

    Returns:
        dict: The claims of a new user with a verified email.
    """
    now = int(time.time())
    claims = {
        "iss": ISSUER[provider],
        "aud": AUDIENCE[provider],
        "iat": now,
        "exp": now + 600,
        "sub": f"{provider}-{uuid.uuid4().hex}",
        "nonce": signin.challenges.nonce_hash(challenge),
        "email": new_email(),
        "email_verified": "true" if provider == "apple" else True,
        **changes,
    }
    return {name: value for name, value in claims.items() if value is not DROP}


def id_token(claims: dict, *, key=KEY, kid="k1", header: dict | None = None) -> str:
    """Sign claims the way a provider does: a JWT under RS256.

    Args:
        claims (dict): What the token says.
        key (rsa.RSAPrivateKey): The key that signs, whatever the header says.
        kid (str): The key the header names.
        header (dict | None): Header fields to replace or to add. DROP leaves one out.

    Returns:
        str: The token.
    """
    head = {"alg": "RS256", "kid": kid, "typ": "JWT", **(header or {})}
    head = {name: value for name, value in head.items() if value is not DROP}
    signed = f"{b64url(json.dumps(head).encode())}.{b64url(json.dumps(claims).encode())}"
    token = f"{signed}.{b64url(key.sign(signed.encode(), padding.PKCS1v15(), hashes.SHA256()))}"
    for part in (token, *token.split(".")[1:]):  # the claims hold the email: they are as secret as the whole
        secret(part)
    return token


def sign_in_with(client, provider: str, token: str, nonce: str, **extra):
    """Bring an ID token to route 6 or 7.

    Args:
        client (TestClient): The relay, in process.
        provider (str): `apple` or `google`.
        token (str): The ID token, good or bad.
        nonce (str): The nonce it is said to have been asked with.
        **extra (str | None): `invite_code`, and for Apple `name`.

    Returns:
        httpx.Response: The reply, not checked.
    """
    return client.post(f"/v1/auth/{provider}", json={TOKEN_FIELD[provider]: token, "nonce": nonce, **extra})
