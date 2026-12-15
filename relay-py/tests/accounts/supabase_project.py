"""A stand-in for the auth server of a Supabase project, on 127.0.0.1: what the relay asks it, and what the page does.

The replies are those that supabase/gotrue v2.199.0 gave to the same requests on 14 December 2026. Google has no page
here: it says yes at once, for whoever the test has put in front of it.
"""

import base64
import hashlib
import json
import math
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, urlencode, urlsplit

from .helpers import DROP, b64url, new_email, secret


def supabase_user(**changes) -> dict:
    """Write a user as GET /user of a Supabase project does.

    The tests of `test_supabase.py` and `test_open_sign_up.py` make their users with this and hand them to
    `SupabaseProject.sign_in`, which keeps the user under the token it makes; `who` then answers the relay with exactly
    this dict. A test that is about one field changes only that one, so nothing else can be the reason for a refusal.
    Inside the stand-in `_from_google`, `_link_for` and `reply` make their people with it too, as the browser test needs
    them.

    Args:
        **changes (object): Fields to replace.

    Returns:
        dict: A new user who signed in with Google, its email confirmed.
    """
    return {
        "id": str(uuid.uuid4()),
        "aud": "authenticated",
        "role": "authenticated",
        "email": new_email(),
        "email_confirmed_at": "2026-12-13T10:11:12.123456Z",
        "phone": "",
        "app_metadata": {"provider": "google", "providers": ["google"]},
        "user_metadata": {"name": "Grace Hopper", "email_verified": True},
        "identities": [{"provider": "google", "identity_data": {"email_verified": True}}],
        "factors": None,
        "is_anonymous": False,
        **changes,
    }


class SupabaseProject:
    """The auth server of one project: its users, its sessions, the mails it has sent."""

    KEY = "sb_publishable_stand-in_0123456789"

    def __init__(self) -> None:
        """Start on a free port, with nobody signed in.

        The fixture `supabase_project` makes one for all the account tests, and
        `test_anyone_signs_in_through_supabase_in_a_browser` one of its own. The server answers each request on a new
        thread (`ThreadingHTTPServer`), beside the relay and the test, so a test can hold the relay's question with
        `reachable` while it sends more. `Handler` is a class inside, so that it can reach this project through
        `project`.
        """
        self.forget()
        project = self

        class Handler(BaseHTTPRequestHandler):
            """Passes a request to the project, and writes its answer."""

            def answer(self) -> None:
                """Answer one request. /user as the test has set it, the rest as the project does, with leave for any
                page.

                `http.server` calls it on the thread of each request, for GET, POST, PUT and OPTIONS alike. The relay's
                `GET /user` goes to `who`, the test's own addresses outside `/auth/v1` to `from_the_test`, and
                everything the page sends to `reply`; a 302 becomes a `Location` header, as the browser expects after
                `/authorize` and `/verify`. Every reply allows any origin, because the page talks to the project from
                another port, as it does to a real project from another site.
                """
                address = urlsplit(self.path)
                query = dict(parse_qsl(address.query))
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or "{}")
                token = self.headers.get("Authorization", "").removeprefix("Bearer ")
                location = None
                if self.command == "OPTIONS":
                    status, reply = 204, b""
                elif address.path == "/auth/v1/user" and self.command == "GET":
                    status, reply = project.who(token)
                elif not address.path.startswith("/auth/v1/"):
                    status, reply = project.from_the_test(address.path, body)
                else:
                    status, reply = project.reply(address.path.removeprefix("/auth/v1"), query, body, token)
                    location = reply if status == 302 else None
                # A browser that is sent somewhere carries no key. Any other request without it stops at the gateway.
                keyless = self.command == "OPTIONS" or location or not address.path.startswith("/auth/v1/")
                if not keyless and self.headers.get("apikey") != project.KEY:
                    status, reply = 401, {"message": "No API key found in request"}
                raw = b"" if location else reply if isinstance(reply, bytes) else json.dumps(reply).encode()
                self.send_response(status)
                if location:
                    self.send_header("Location", location)
                for name, value in (
                    ("Content-Length", str(len(raw))),
                    ("Access-Control-Allow-Origin", "*"),
                    ("Access-Control-Allow-Headers", "apikey, authorization, content-type"),
                    ("Access-Control-Allow-Methods", "GET, POST, PUT"),
                ):
                    self.send_header(name, value)
                self.end_headers()
                try:
                    self.wfile.write(raw)
                except OSError:
                    pass  # the relay stopped waiting

            do_GET = do_POST = do_PUT = do_OPTIONS = answer  # noqa: N815 (the names http.server looks for)

            def log_message(self, *args) -> None:
                """Print nothing: the requests would fill the test output.

                `http.server` calls it each time it would print a line about a request; leaving it empty keeps the
                output of pytest readable. Nothing is lost: `asked` counts the questions that the tests look at.

                Args:
                    *args (object): What http.server wanted to print.
                """
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.httpd.server_port}/auth/v1"
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def forget(self) -> None:
        """Start afresh: no session, no question asked yet, every answer as it should be.

        `__init__` calls it to start, and the fixture `project` before each test, so a test never meets the people, the
        mails or the settings of the one before. `asked`, `status`, `body` and `reachable` are what tests change to make
        the project refuse, talk nonsense or fall silent; here they are back to normal.
        """
        self.users: dict[str, dict] = {}  # access token -> the user
        self.asked, self.status, self.body = 0, 0, None  # a status or a body to answer with, whatever the token
        self.reachable = threading.Event()  # cleared: the project takes the question and stays silent
        self.reachable.set()
        # What only a browser needs: who has registered, the mails and their links, the codes on their way back.
        self.people: dict[str, dict] = {}  # email -> {"user": ..., "password": ...}
        self.mails: list[dict] = []
        self.links: dict[str, dict] = {}
        self.codes: dict[str, dict] = {}
        self.sessions: dict[str, dict] = {}  # refresh token -> {"user": ..., "method": ...}
        self.at_google: dict | None = None  # who sits in front of Google. None: somebody who says no
        self.ended = 0  # sessions the page has ended

    # ------------------------------------------------------------------------------- what the relay asks

    def who(self, token: str) -> tuple[int, object]:
        """Say who an access token speaks for, or what the test has set in place of that.

        `Handler.answer` calls it on the request's own thread whenever the relay's `_ask` sends `GET /user`. It counts
        the question first, so a test can wait until the relay has asked, then stays silent while `reachable` is
        cleared, up to five seconds. `status` and `body` let a test answer with an error or with nonsense whatever the
        token; otherwise a token that `sign_in` gave out names its user, and any other gets 403.

        Args:
            token (str): The access token.

        Returns:
            tuple[int, object]: The status, and the user or the body of the test.
        """
        self.asked += 1
        self.reachable.wait(5)
        known = self.users.get(token)
        status = self.status or (200 if known else 403)
        return status, (known or {"error_code": "bad_jwt"}) if self.body is None else self.body

    def sign_in(self, user: dict, **changes) -> str:
        """Open a session, as the page does at Supabase, and give its access token.

        The tests call this for every token they bring to the relay, and `_open` for every session that the page opens.
        The claims are those of a real access token, and a test changes the one it is about; the signature is made up,
        because the relay never checks it: the project vouches by answering `who`. Every part goes to `secret`, so the
        search of the log at the end covers it.

        Args:
            user (dict): What GET /user is to say, from `supabase_user`.
            **changes (object): Claims of the token to replace or to add. DROP leaves one out.

        Returns:
            str: The token. Its signature is a made-up one: the project vouches for the whole.
        """
        now = math.floor(time.time())
        claims = {
            "iss": self.url,
            "sub": user["id"],
            "aud": "authenticated",
            "exp": now + 3600,
            "iat": now,
            "email": user["email"],
            "role": user["role"],
            "amr": [{"method": "oauth", "timestamp": now}],
            "session_id": str(uuid.uuid4()),
            "is_anonymous": user["is_anonymous"],
            **changes,
        }
        claims = {name: value for name, value in claims.items() if value is not DROP}
        signed = ".".join(b64url(json.dumps(part).encode()) for part in ({"alg": "ES256", "kid": "k1"}, claims))
        token = f"{signed}.{b64url(uuid.uuid4().bytes * 4)}"
        for part in (token, *token.split(".")[1:]):
            secret(part)
        self.users[token] = user
        return token

    # -------------------------------------------------------------------------------- what the page asks

    def from_the_test(self, path: str, body: dict) -> tuple[int, object]:
        """Answer the test itself, which plays the person: it reads the mails, and says who sits in front of Google.

        `Handler.answer` sends here every address outside `/auth/v1`, which no real project has: they belong to the
        test, which plays the person. `web_signin.js` reads the mails here (`mailed`), counts the sessions that the page
        has ended (`ended`), and puts somebody in front of Google (`atGoogle`) before it clicks the button.

        Args:
            path (str): `/mails`, `/ended` (how many sessions the page has ended) or `/google`.
            body (dict): For /google the person (`email`, `name`), empty for one who says no.

        Returns:
            tuple[int, object]: 200 and the mails, or nothing.
        """
        if path == "/mails":
            return 200, self.mails
        if path == "/ended":
            return 200, {"ended": self.ended}
        self.at_google = body or None
        return 200, {}

    def reply(self, path: str, query: dict, body: dict, token: str) -> tuple[int, object]:
        """Answer the page, or send the browser on.

        `Handler.answer` passes it every request of the page under `/auth/v1` except the relay's `GET /user`. Each path
        does what the real project did on 14 December: `/authorize` and `/verify` send the browser on, `/otp` and
        `/recover` send a mail, `/token` opens or renews a session, `PUT /user` sets the password, and `/logout` ends a
        session. `/signup` is there for `web_signin.js` to play a stranger who registers somebody else's address with a
        password of their own.

        Args:
            path (str): What follows /auth/v1.
            query (dict): The query of the address.
            body (dict): The JSON that was sent.
            token (str): The access token that came along, for /user and /logout.

        Returns:
            tuple[int, object]: The status and the JSON. For 302 the address to go to.
        """
        if path == "/settings":
            return 200, {"external": {"google": True, "apple": False, "email": True}, "mailer_autoconfirm": False}
        if path == "/authorize":
            return 302, self._from_google(query)
        if path == "/verify":
            return 302, self._from_a_mail(query["token"])
        if path == "/otp":
            return self._link_for(query, body)
        if path == "/signup":  # not the page's way: a stranger who registers somebody else's address with a password
            user = supabase_user(email=body["email"], email_confirmed_at=None, user_metadata=body.get("data") or {})
            self.people[body["email"]] = {"user": user, "password": secret(body["password"])}
            return 200, user
        if path == "/recover":
            if body["email"] in self.people:
                self._send_mail("recovery", query, body["email"])
            return 200, {}  # the same for an address nobody has
        if path == "/logout":
            self._end(token)
            return 204, b""
        if path == "/user":
            return self._change(token, body)
        return self._session(query["grant_type"], body)

    def _from_google(self, query: dict) -> str:
        """Come back from Google at once.

        `reply` sends `/authorize` here, after the page's `leaveFor` has sent the browser to the project. There is no
        Google page: the person that the test has put in front (`at_google`) says yes at once, and when nobody is there
        the answer is no. Either way the browser goes back to the page, with a code for `_session` or with the error
        that `cameBack` shows.

        Args:
            query (dict): `provider`, `redirect_to` and the challenge, as the page sent them.

        Returns:
            str: The page's address with a code, or with the error of somebody who said no.
        """
        assert query["provider"] == "google" and query["prompt"] == "select_account", query
        if self.at_google is None:
            return query["redirect_to"] + "?error=access_denied&error_description=the+user+said+no"
        email, name = self.at_google["email"], self.at_google["name"]
        person = self.people.setdefault(email, {"user": supabase_user(email=email, user_metadata={"name": name})})
        return self._with_code(query["redirect_to"], person["user"], "oauth", query)

    def _link_for(self, query: dict, body: dict) -> tuple[int, object]:
        """Send the mail with a link: one that makes the account, or signs in to the one the address has.

        An address that a stranger registered without confirming it is taken back: their password stops working.

        `reply` sends `/otp` here, when the page's `sendLink` asks for a new account by mail. A known, confirmed address
        gets a `magiclink`, any other a `signup` mail and a user whose email identity is not verified yet, so the relay
        would refuse its token until the link is opened. The answer is the same either way, so nobody learns from it
        whether an address has an account.

        Args:
            query (dict): `redirect_to`.
            body (dict): `email` and `create_user`.

        Returns:
            tuple[int, object]: 200 and nothing, whoever the address belongs to.
        """
        known = self.people.get(body["email"])
        if known and known["user"]["email_confirmed_at"]:
            self._send_mail("magiclink", query, body["email"])
        else:
            assert body["create_user"] is True, body
            user = supabase_user(email=body["email"], email_confirmed_at=None, user_metadata={})
            user["identities"] = [{"provider": "email", "identity_data": {"email_verified": False}}]
            self.people[body["email"]] = {"user": user, "password": None}
            self._send_mail("signup", query, body["email"])
        return 200, {}

    def _send_mail(self, kind: str, query: dict, email: str) -> None:
        """Put a mail with a link into `mails`.

        `_link_for` sends the `signup` and `magiclink` mails, and `reply` the `recovery` mail of `/recover`. Nothing is
        really sent: `web_signin.js` reads the list through `from_the_test` and opens the link itself, in the browser
        that plays the person's mail program. The link carries no challenge, like the links that the page asks a real
        project for, so it can be opened on any device.

        Args:
            kind (str): `signup`, `magiclink` or `recovery`.
            query (dict): `redirect_to`.
            email (str): Who it goes to.
        """
        token = secret(uuid.uuid4().hex)
        self.links[token] = {"to": query["redirect_to"], "email": email, "kind": kind, "used": False}
        link = f"{self.url}/verify?" + urlencode({"token": token, "type": kind, "redirect_to": query["redirect_to"]})
        self.mails.append({"to": email, "kind": kind, "link": link})

    def _from_a_mail(self, token: str) -> str:
        """Open the link of a mail, which works once. Opening it is what confirms the address.

        `reply` sends `/verify` here, when the browser opens the link of a mail. The session goes back behind the `#`,
        where `boot` finds it and `cameBack` asks the project whose it is, before it shows the card for the password.
        Its method is `otp`, so the relay ends every earlier sign-in of the person once the page trades a renewal of
        this session.

        Args:
            token (str): What the link carries.

        Returns:
            str: The page's address with the session itself, behind the `#`, or with an error for a link that was used.
                Its access token is six minutes old already, as if somebody had read the mail late: the page must
                renew it before the relay takes it.
        """
        link = self.links[token]
        if link["used"]:
            failed = {"error": "access_denied", "error_code": "otp_expired", "error_description": "Link is invalid"}
            return f"{link['to']}#{urlencode(failed)}"
        link["used"] = True
        user = self.people[link["email"]]["user"]
        user["email_confirmed_at"] = "2026-12-14T10:11:12.123456Z"
        for identity in user.get("identities") or []:
            if identity["provider"] == "email":
                identity["identity_data"]["email_verified"] = True
        opened = self._open(user, "otp", age=360)
        del opened["user"]
        return f"{link['to']}#{urlencode({**opened, 'token_type': 'bearer', 'type': link['kind']})}"

    def _with_code(self, to: str, user: dict, method: str, challenge: dict) -> str:
        """Write the address that brings a one-time code back to the page.

        Only `_from_google` calls this. The code waits in `codes` with the challenge that the page sent to `/authorize`,
        and `_session` gives the session only to whoever brings the matching verifier.

        Args:
            to (str): The page.
            user (dict): Whose session the code opens.
            method (str): How the person got in, for the `amr` claim.
            challenge (dict): Holds `code_challenge` and `code_challenge_method`.

        Returns:
            str: The address with the code.
        """
        code = secret(str(uuid.uuid4()))
        self.codes[code] = {"user": user, "method": method, "challenge": challenge}
        return f"{to}?code={code}"

    def _session(self, grant: str, body: dict) -> tuple[int, object]:
        """Open a session, or renew one.

        `reply` sends every `/token` here. The page uses `pkce` when it comes back from Google, `password` for the email
        and password of its card, and `refresh_token` before it trades the session of a mail's link, which is too old by
        then. A wrong password, an address not yet confirmed, a used code or an ended session get the refusals of the
        real project, which the page shows in its own words.

        Args:
            grant (str): `pkce`, `password` or `refresh_token`.
            body (dict): What that grant asks for.

        Returns:
            tuple[int, object]: 200 with the tokens, or the refusal.
        """
        if grant == "password":
            person = self.people.get(body["email"], {})
            if not person.get("password") or person["password"] != body["password"]:
                return 400, {"error_code": "invalid_credentials", "msg": "Invalid login credentials"}
            if not person["user"]["email_confirmed_at"]:
                return 400, {"error_code": "email_not_confirmed", "msg": "Email not confirmed"}
            found = {"user": person["user"], "method": "password"}
        elif grant == "refresh_token":
            found = self.sessions.pop(body["refresh_token"], None)
        else:
            found, verifier = self.codes.get(body["auth_code"]), body["code_verifier"]
            if found:
                hashed = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
                sent = found["challenge"]
                if sent["code_challenge"] != (hashed if sent["code_challenge_method"] == "s256" else verifier):
                    return 400, {"error_code": "bad_code_verifier", "msg": "code challenge does not match"}
                del self.codes[body["auth_code"]]
        if not found:
            return 404, {"error_code": "flow_state_not_found", "msg": "invalid flow state"}
        return 200, self._open(found["user"], found["method"])

    def _open(self, user: dict, method: str, age: int = 0) -> dict:
        """Open a session, or go on with one under new tokens.

        `_session` calls it for every session it opens or renews, and `_from_a_mail` for the session that a link brings.
        The method stays with the session, so a session renewed after a mail's link still says `otp`, and the relay
        still sees that it began with a mail. The access token comes from `sign_in`, so the relay can ask `who` about it
        like any other.

        Args:
            user (dict): Whose.
            method (str): How the person got in, for the `amr` claim. It stays when the session is renewed.
            age (int): How many seconds old its access token is to look.

        Returns:
            dict: What POST /token answers.
        """
        refresh = secret(uuid.uuid4().hex[:12])
        self.sessions[refresh] = {"user": user, "method": method}
        now = math.floor(time.time())
        token = self.sign_in(user, iat=now - age, amr=[{"method": method, "timestamp": now - age}])
        self.sessions[refresh]["access_token"] = token
        return {"access_token": token, "refresh_token": refresh, "expires_in": 3600, "user": user}

    def _end(self, token: str) -> None:
        """End the session of an access token: the token and the session's refresh token stop working.

        `reply` sends `/logout` here, when the page's `leaveProject` ends a session after `supabase` has traded it, or
        when the page is left halfway. `ended` counts it for `web_signin.js`, which waits for that count to grow.

        Args:
            token (str): The access token.
        """
        self.users.pop(token, None)
        for refresh in [r for r, found in self.sessions.items() if found.get("access_token") == token]:
            del self.sessions[refresh]
        self.ended += 1

    def _change(self, token: str, body: dict) -> tuple[int, object]:
        """Set another password, and the name, for whoever the token speaks for.

        `reply` sends `PUT /user` here, when the page's `renewPassword` sets the password chosen after a mail's link,
        with the name for a new account. A session that `_end` has closed gets 403, and the password of before 422, the
        answers the page must show. From then on a `password` sign-in works with the new password only.

        Args:
            token (str): The access token of the session.
            body (dict): `password`, and `data` with the name.

        Returns:
            tuple[int, object]: 200 and the user, 422 for the password of before, 403 for a session that has ended.
        """
        if token not in self.users:
            return 403, {
                "error_code": "session_not_found",
                "msg": "Session from session_id claim in JWT does not exist",
            }
        person = self.people[self.users[token]["email"]]
        if person.get("password") == body["password"]:  # one who came through Google has none yet
            return 422, {
                "error_code": "same_password",
                "msg": "New password should be different from the old password.",
            }
        person["password"] = secret(body["password"])
        person["user"]["user_metadata"].update(body.get("data") or {})
        return 200, person["user"]
