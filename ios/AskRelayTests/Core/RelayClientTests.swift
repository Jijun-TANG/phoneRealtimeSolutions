//  RelayClientTests.swift — what each call puts on the wire, what a refusal becomes, and the ask
//  stream: its events, its retries with the same key, and what a cancel does.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Call by call: the request it puts on the wire, and what its reply or its refusal becomes.
struct RelayClientTests {
    private let transport = FakeTransport()
    private let base = URL(string: "http://mac.local:8000")!

    /// A client of the scripted relay.
    ///
    /// Every call makes a new client, but all clients of a test share one `FakeTransport`. So its replies are taken in
    /// the order they were queued, and its `requests` hold everything that was sent. The app makes its clients in the
    /// same way, a fresh one for a call: `authorized` with the token of the relay in use, `attemptSignIn` with none.
    ///
    /// - Parameter token: `String?`, nil: nobody has signed in yet.
    /// - Returns: `RelayClient`.
    private func client(token: String? = Samples.token) -> RelayClient {
        RelayClient(baseURL: base, token: token, transport: transport)
    }

    /// The `Authorization` header of a signed-in call.
    ///
    /// The tests of the routes that need a token compare the header of each request with it. It is made from
    /// `Samples.token`, the token that `client` gets when a test names no other.
    private var bearer: String { "Bearer \(Samples.token)" }

    /// Reads one header.
    ///
    /// It looks into a request that `FakeTransport` has kept. The nil is often the result a test wants: `/healthz` and
    /// the routes of signing in must have no `Authorization` at all.
    ///
    /// - Parameters:
    ///   - request: `URLRequest?`.
    ///   - name: `String`.
    /// - Returns: `String?`, nil without a request, or without the header.
    private func header(_ request: URLRequest?, _ name: String) -> String? {
        request?.value(forHTTPHeaderField: name)
    }

    // MARK: Relay and session

    /// Asked of an address nobody has signed in to, with 4 seconds to answer. A token the client has is not sent.
    ///
    /// The scripted relay answers as a Mac does, and `RelayClient.health` reads its name and takes the time. In the app
    /// `greet` asks this of an address that was just typed, and `refreshStatus` asks it of the relay in use, for the
    /// dot beside its name. `health` builds its request itself and not with `request`, where the token is added. That
    /// is why the last check finds none, although the client has one.
    @Test func healthNeedsNoTokenAndIsShort() async throws {
        transport.on("GET", "/healthz", .json(#"{"ok": true, "name": "Mac mini", "kind": "mac"}"#))
        let (health, ms) = try await client().health()
        #expect(health.ok && health.name == "Mac mini" && health.kind == "mac" && ms >= 0)
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "http://mac.local:8000/healthz" && request.timeoutInterval == 4)
        #expect(header(request, "Authorization") == nil)
    }

    /// One only saves time and the other only tidies up: neither is worth an error.
    ///
    /// The first request meets a broken network, the second one a route that nobody has scripted. Both calls come back
    /// as if nothing had happened, and only the list of requests shows what they tried. In the app `prepare` repeats
    /// `warm` in a task of its own, and `newSession` and `signOut` send `endSession` without waiting for it: an error
    /// would reach nobody there.
    @Test func warmAndEndSessionSwallowFailures() async {
        let id = UUID(uuidString: "829BDE89-2C30-42EF-A97B-5E75035481CD")!
        transport.on("POST", "/v1/warm", .failure(URLError(.notConnectedToInternet)))
        await client().warm()
        await client().endSession(id)  // not scripted: a 404
        #expect(
            transport.requests.map(\.url?.path) == [
                "/v1/warm", "/v1/sessions/829bde89-2c30-42ef-a97b-5e75035481cd/end",
            ])
        #expect(transport.requests.allSatisfy { $0.httpMethod == "POST" && header($0, "Authorization") == bearer })
    }

    /// The subject goes into the model's prompt: nil or blank, the field is left out.
    ///
    /// Three sessions are opened one after the other: with a subject, without one, and with white space only. The reply
    /// is one that a relay has really sent, so its id and its time limits are read as well. In the app `ensureSession`
    /// makes this call with the subject of the settings, before the first photo and again after the subject has
    /// changed.
    @Test func createSessionSendsTheSubjectOnlyWhenThereIsOne() async throws {
        transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
        let info = try await client().createSession(deviceLabel: "iPhone", subject: "culture générale", locale: "fr-FR")
        #expect(
            info.sessionId == UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd")
                && info.deadlines == [5, 10, 30, 60])
        _ = try await client().createSession(deviceLabel: "iPhone", subject: nil, locale: "fr-FR")
        _ = try await client().createSession(deviceLabel: "iPhone", subject: "  \n", locale: "fr-FR")
        let requests = transport.requests
        #expect(requests[0].jsonBody == ["device_label": "iPhone", "subject": "culture générale", "locale": "fr-FR"])
        #expect(requests[1].jsonBody == ["device_label": "iPhone", "locale": "fr-FR"])
        #expect(requests[2].jsonBody == ["device_label": "iPhone", "locale": "fr-FR"])
        #expect(
            header(requests[0], "Content-Type") == "application/json" && header(requests[0], "Authorization") == bearer)
    }

    /// The relay answers 422 to a longer field, and without a session there is no ask: the client cuts instead.
    ///
    /// The limits are those of `SessionIn` in the Python relay and of `create_session` in the Rust relay. Both count
    /// characters and not bytes, which is why the name is made of 150 accented letters: cut by bytes, it would come out
    /// shorter. An empty name becomes "iPhone", because the relays refuse a session without one. `FakeTransport` itself
    /// checks nothing, so the test reads the fields out of the requests.
    @Test func createSessionStaysInsideTheRelaysLimits() async throws {
        transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
        _ = try await client().createSession(
            deviceLabel: String(repeating: "é", count: 150), subject: String(repeating: "x", count: 300),
            locale: "en_US@rg=frzzzz;calendar=gregorian")
        _ = try await client().createSession(deviceLabel: " ", subject: nil, locale: "")
        let first = try #require(transport.requests[0].jsonBody)
        let second = try #require(transport.requests[1].jsonBody)
        #expect(
            first["device_label"]?.unicodeScalars.count == 100 && first["subject"]?.count == 200
                && first["locale"] == "en_US@rg=frzzzz;cale")
        #expect(second == ["device_label": "iPhone"])
    }

    // MARK: History

    /// The sessions, one session and a photo: ids in lower case, the token, and no body.
    ///
    /// Each reply is scripted under a path with the id in small letters. An id written in another way would miss it,
    /// get a 404 and end the test. In the app `reloadHistory`, `loadSession` and `photo` make these calls, each inside
    /// `authorized`. Behind the Rust relay it is the Python relay that answers for the list and the photo, while the
    /// single session comes from the Rust relay itself.
    @Test func historyCallsDecodeTheCapturedReplies() async throws {
        let session = UUID(uuidString: "829bde89-2c30-42ef-a97b-5e75035481cd")!
        let question = UUID(uuidString: "24bd5061-01a8-4121-a293-952cef10388b")!
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        transport.on("GET", "/v1/sessions", .json(Samples.sessionsList))
        transport.on("GET", "/v1/sessions/\(session.uuidString.lowercased())", .json(Samples.sessionDetailRust))
        transport.on("GET", "/v1/questions/\(question.uuidString.lowercased())/image", .data(jpeg))
        #expect(try await client().sessions().first?.id == session)
        #expect(try await client().sessionDetail(session).asks.first?.questions?.first?.id == question)
        #expect(try await client().questionImage(question) == jpeg)
        #expect(
            transport.requests.allSatisfy {
                $0.httpMethod == "GET" && header($0, "Authorization") == bearer && $0.httpBody == nil
            })
    }

    /// The relay's limits, 500 characters and 1 to 50 hits, are kept on this side too.
    ///
    /// `RelayClient.search` writes its query with `formEncoded`, and the test compares the whole address, character by
    /// character. A search for white space comes back empty, and the number of requests shows that nothing was sent for
    /// it. In the app `AppModel.search` calls it once the user pauses in typing, and on the Python relay the words are
    /// then compared with the stored questions by their meaning.
    @Test func searchEncodesTheQuestionAndAsksNothingWhenEmpty() async throws {
        transport.on("GET", "/v1/search", .json(Samples.search))
        let hits = try await client().search("C++ & café ? 50%", limit: 500)
        #expect(hits.first?.answerText == "Canberra")
        // "+" must travel as %2B: a server reads a bare "+" in a query as a space.
        #expect(
            transport.requests.first?.url?.absoluteString
                == "http://mac.local:8000/v1/search?q=C%2B%2B%20%26%20caf%C3%A9%20%3F%2050%25&k=50")
        #expect(try await client().search("  \n ").isEmpty && transport.requests.count == 1)
        _ = try await client().search(String(repeating: "a", count: 600), limit: 0)
        #expect(transport.requests.last?.url?.query == "q=\(String(repeating: "a", count: 500))&k=1")
    }

    // MARK: Signing in

    /// Every route called before there is a token, with its fields by name; an optional one left empty is not sent.
    ///
    /// First every route gets a captured reply, then all the calls are made, and only at the end the requests are
    /// compared one by one. The names of the fields are an agreement with `read_fields` in the Python relay: a required
    /// field under another name would come back as a 422. In the app `attemptSignIn` makes its client without a token
    /// anyway. This test goes further and shows that even a client that has one keeps it to itself.
    @Test func theSignInRoutesSendTheirFieldsAndNeverAnOldToken() async throws {
        let signedIn = client()  // has a token: it must not travel to the routes that make one
        transport.on("GET", "/v1/auth/config", .json(Samples.authConfig))
        transport.on("POST", "/v1/auth/challenge", .json(Samples.authChallenge))
        for path in ["login", "signup", "reset"] {
            transport.on(
                "POST", "/v1/auth/email/\(path)", .json(Samples.authResult, status: path == "signup" ? 201 : 200))
        }
        for path in ["apple", "google", "exchange"] {
            transport.on("POST", "/v1/auth/\(path)", .json(Samples.authResult))
        }

        #expect(try await signedIn.authConfig().providers.contains("google"))
        #expect(try await signedIn.authChallenge().expiresIn == 600)
        #expect(try await signedIn.signIn(email: "ada@example.com", password: "correct horse").token == Samples.token)
        #expect(
            try await signedIn.signUp(
                name: "Ada", email: "ada@example.com", password: "correct horse", inviteCode: "ABCDE-FGHJK"
            ).created)
        _ = try await signedIn.resetPassword(
            email: "ada@example.com", code: "QRSTV-WXYZ0", newPassword: "battery staple")
        _ = try await signedIn.signInWithApple(
            identityToken: "aaa.bbb.ccc", nonce: "n-1", name: "Ada L", inviteCode: "ABCDE-FGHJK")
        _ = try await signedIn.signInWithApple(identityToken: "aaa.bbb.ccc", nonce: "n-2", name: "", inviteCode: nil)
        _ = try await signedIn.signInWithGoogle(idToken: "ddd.eee.fff", nonce: "n-3", inviteCode: nil)
        _ = try await signedIn.exchange(code: "one-time-code", verifier: "the-verifier")
        _ = try await signedIn.exchange(code: "qr-code")

        let sent = transport.requests
        #expect(sent.allSatisfy { header($0, "Authorization") == nil })
        #expect(
            sent.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" } == [
                "GET /v1/auth/config", "POST /v1/auth/challenge", "POST /v1/auth/email/login",
                "POST /v1/auth/email/signup",
                "POST /v1/auth/email/reset", "POST /v1/auth/apple", "POST /v1/auth/apple", "POST /v1/auth/google",
                "POST /v1/auth/exchange", "POST /v1/auth/exchange",
            ])
        #expect(sent[0].httpBody == nil)
        // No field: "{}", an empty JSON object, not an empty body.
        #expect(sent[1].jsonBody == [:] && header(sent[1], "Content-Type") == "application/json")
        #expect(sent[2].jsonBody == ["email": "ada@example.com", "password": "correct horse"])
        #expect(
            sent[3].jsonBody == [
                "name": "Ada", "email": "ada@example.com", "password": "correct horse", "invite_code": "ABCDE-FGHJK",
            ])
        #expect(sent[4].jsonBody == ["email": "ada@example.com", "code": "QRSTV-WXYZ0", "password": "battery staple"])
        #expect(
            sent[5].jsonBody == [
                "identity_token": "aaa.bbb.ccc", "nonce": "n-1", "name": "Ada L", "invite_code": "ABCDE-FGHJK",
            ])
        #expect(sent[6].jsonBody == ["identity_token": "aaa.bbb.ccc", "nonce": "n-2"])  // an empty name is no name
        #expect(sent[7].jsonBody == ["id_token": "ddd.eee.fff", "nonce": "n-3"])
        #expect(sent[8].jsonBody == ["code": "one-time-code", "verifier": "the-verifier"])
        #expect(sent[9].jsonBody == ["code": "qr-code"])
    }

    /// The relay is the one that says "weak password": the client does not drop what it was asked to send.
    ///
    /// The scripted relay refuses the two empty texts, and the call throws that refusal. What counts is the request
    /// behind it, in which both fields are there. Only what passes through `optional` is left out when it is empty, an
    /// invite code for example. The app itself does not get this far, because `signInWithEmail` already stops an empty
    /// field.
    @Test func aRequiredFieldIsSentEvenWhenEmpty() async throws {
        transport.on(
            "POST", "/v1/auth/email/login",
            .status(401, detail: "Wrong email or password.", code: "invalid_credentials"))
        await #expect(throws: RelayError.self) { try await client(token: nil).signIn(email: "", password: "") }
        #expect(transport.requests.first?.jsonBody == ["email": "", "password": ""])
    }

    /// Every route the app calls with a token to manage the account. A POST without a field still sends `{}`.
    ///
    /// All routes are scripted first, the one for a one-time code with two replies in a row. Then the calls follow, and
    /// at the end the test reads back what each of them has sent. In the app `refreshAccount`, `rename`,
    /// `changePassword`, `signOutEverywhere` and `deleteAccount` make these calls, inside `authorized`; only the
    /// one-time codes are asked for by the relay's page instead. The replies to a new password and to signing out
    /// everywhere must bring another token, because the old one is dead from then on.
    @Test func theAccountRoutesSendTheTokenAndTheirFields() async throws {
        transport.on("GET", "/v1/me", .json(Samples.account))
        transport.on("PATCH", "/v1/me", .json(Samples.mePatch))
        transport.on("POST", "/v1/me/password", .json(Samples.mePassword))
        transport.on("POST", "/v1/me/tokens/rotate", .json(Samples.meTokensRotate))
        transport.on("POST", "/v1/me/delete", .status(204))
        transport.on(
            "POST", "/v1/me/app-code", .json(Samples.appCode, status: 201), .json(Samples.appCodeForQR, status: 201))

        #expect(try await client().me().email == "ada.cf77f4@example.org")
        #expect(try await client().rename(to: "Countess Ada").name == "Countess Ada")
        let changed = try await client().changePassword(current: "correct horse", new: "battery staple").token
        let rotated = try await client().rotateToken()
        #expect(
            changed.hasSuffix(".00f55990310e1e33f4aafefc7618d62cf90324ecf1434d2ea9c03284940a0566")
                && changed != Samples.token)
        #expect(rotated.token != changed && rotated.token != Samples.token && rotated.account.methods == ["password"])
        try await client().deleteAccount(currentPassword: "battery staple")
        try await client().deleteAccount()
        #expect(try await client().appCode(challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM").expiresIn == 60)
        #expect(try await client().appCode().link?.hasPrefix("askrelay://account?") == true)

        let sent = transport.requests
        #expect(sent.allSatisfy { header($0, "Authorization") == bearer })
        #expect(
            sent.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" } == [
                "GET /v1/me", "PATCH /v1/me", "POST /v1/me/password", "POST /v1/me/tokens/rotate",
                "POST /v1/me/delete", "POST /v1/me/delete", "POST /v1/me/app-code", "POST /v1/me/app-code",
            ])
        #expect(sent[0].httpBody == nil)
        #expect(sent[1].jsonBody == ["name": "Countess Ada"])
        #expect(sent[2].jsonBody == ["current_password": "correct horse", "new_password": "battery staple"])
        #expect(sent[3].jsonBody == [:])
        #expect(sent[4].jsonBody == ["current_password": "battery staple"])
        #expect(sent[5].jsonBody == [:])
        #expect(sent[6].jsonBody == ["challenge": "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"])
        #expect(sent[7].jsonBody == [:])
        #expect(sent.dropFirst().allSatisfy { header($0, "Content-Type") == "application/json" })
    }

    /// The header is missing altogether, not "Bearer" with nothing behind it.
    ///
    /// The call is `me`, a route that wants a token, and the scripted relay refuses it as a real one would. The refusal
    /// arrives as `RelayError.http`, because the token check sends a sentence but no `code`. In the app this cannot
    /// happen: without a token `authorized` stops before it makes a client.
    @Test func aClientWithoutATokenSendsNoAuthorization() async throws {
        transport.on("GET", "/v1/me", .status(401, detail: "missing or invalid token"))
        await #expect(throws: RelayError.http(401, "missing or invalid token")) { try await client(token: nil).me() }
        #expect(header(transport.requests.first, "Authorization") == nil)
    }

    // MARK: Refusals

    /// All four parts of it, for the app model to choose by. `Retry-After` is read in seconds only: a date gives nil.
    ///
    /// Four refusals are queued for one route, and the same sign-in is tried four times: `FakeTransport` hands out the
    /// next one each time. `RelayClient.send` sees a status that is no success and lets `refusal` read the body and the
    /// header. In the app the error goes on to `SignInError`, which chooses the sentence by the `code` and turns the
    /// seconds into minutes.
    @Test func anAccountRefusalCarriesStatusCodeDetailAndRetryAfter() async throws {
        transport.on(
            "POST", "/v1/auth/email/login",
            .status(401, detail: "Wrong email or password.", code: "invalid_credentials"),
            .status(429, detail: "Too many attempts. Try again later.", code: "too_many_attempts", retryAfter: 840),
            .json(#"{"detail": "Busy.", "code": "busy"}"#, status: 429, headers: ["Retry-After": " 2 "]),
            .json(
                #"{"detail": "Busy.", "code": "busy"}"#, status: 429,
                headers: ["Retry-After": "Wed, 21 Oct 2026 07:28:00 GMT"]))
        let attempt = { try await client(token: nil).signIn(email: "ada@example.com", password: "nope") }
        await #expect(
            throws: RelayError.api(
                status: 401, code: "invalid_credentials", detail: "Wrong email or password.", retryAfter: nil)
        ) {
            try await attempt()
        }
        await #expect(
            throws: RelayError.api(
                status: 429, code: "too_many_attempts", detail: "Too many attempts. Try again later.", retryAfter: 840)
        ) {
            try await attempt()
        }
        await #expect(throws: RelayError.api(status: 429, code: "busy", detail: "Busy.", retryAfter: 2)) {
            try await attempt()
        }
        await #expect(throws: RelayError.api(status: 429, code: "busy", detail: "Busy.", retryAfter: nil)) {
            try await attempt()
        }  // a date, not seconds
    }

    /// Ten bodies, also from the account routes: nothing is guessed, and an empty or a numeric `code` is none.
    ///
    /// The bodies are queued on one route, and `me` is called once for each of them, in the same order. The difference
    /// between the two kinds of error counts in the app: `AppModel.failed` takes a status of 500 or more without a code
    /// for a Python relay that is not running, and says so on the banner. The status alone decides only for a 401:
    /// whatever its form, `authorized` then asks whether the token is still good.
    @Test func aRefusalWithoutACodeStaysAnHTTPError() async throws {
        transport.on(
            "GET", "/v1/me",
            .status(401, detail: "missing or invalid token"),
            // FastAPI's own 422: "detail" is a list, there is no sentence to show.
            .json(#"{"detail": [{"type": "missing", "loc": ["body", "name"], "msg": "Field required"}]}"#, status: 422),
            .json("<html>Bad Gateway</html>", status: 502),
            .status(500),
            // What an account route answers without a code: the front door while the Python relay
            // is down, FastAPI for a route it does not have, a crash (text/plain).
            .json(#"{"detail":"the Python relay does not answer at http://127.0.0.1:8001"}"#, status: 502),
            .json(#"{"detail":"Not Found"}"#, status: 404),
            .json(#"{"detail":"Method Not Allowed"}"#, status: 405),
            .json("Internal Server Error", status: 500),
            .json(#"{"detail": "Slow down.", "code": ""}"#, status: 429, headers: ["Retry-After": "5"]),
            .json(#"{"detail": "Slow down.", "code": 7}"#, status: 429))
        for expected in [
            RelayError.http(401, "missing or invalid token"), .http(422, ""), .http(502, ""), .http(500, ""),
            .http(502, "the Python relay does not answer at http://127.0.0.1:8001"), .http(404, "Not Found"),
            .http(405, "Method Not Allowed"), .http(500, ""),
            .http(429, "Slow down."), .http(429, "Slow down."),
        ] {
            await #expect(throws: expected) { try await client().me() }
        }
    }

    /// The sentence a screen can show for each case, with and without a detail.
    ///
    /// Nothing is sent: the errors are made by hand and asked for their sentence, their `status` and their `code`. In
    /// the app `AppModel.run` puts that sentence on the card of a question that has failed, and `Notice` shows it when
    /// the app has no words of its own. The last lines match an error against a pattern, as `Notice` does for a 502.
    @Test func relayErrorSaysItsStatusAndCodeAndReadsWell() {
        let refusal = RelayError.api(
            status: 409, code: "email_in_use", detail: "This email already has an account.", retryAfter: nil)
        #expect(refusal.status == 409 && refusal.code == "email_in_use")
        #expect(refusal.errorDescription == "This email already has an account.")
        #expect(
            RelayError.api(status: 503, code: "provider_unavailable", detail: "", retryAfter: nil).errorDescription
                == "The relay answered 503.")
        #expect(
            RelayError.http(404, "unknown session").status == 404 && RelayError.http(404, "unknown session").code == nil
        )
        #expect(RelayError.http(404, "unknown session").errorDescription == "unknown session (404)")
        #expect(RelayError.http(500, "").errorDescription == "The relay answered 500.")
        #expect(
            RelayError.badResponse.status == nil
                && RelayError.badResponse.errorDescription == "The relay sent something unexpected.")
        // The patterns the app model and Relay mode already use keep working.
        if case .http(404, _) = RelayError.http(404, "unknown session") {
        } else {
            Issue.record("the .http pattern no longer matches")
        }
    }

    /// A field missing, no JSON, no body at all: one error, and no decoding detail on screen.
    ///
    /// Three replies are queued on `GET /v1/me`, all of them with a status that means success. `RelayClient.send` lets
    /// them pass, and the private `decode` turns the failure to read them into one error. In the app `reach` uses this
    /// to tell a relay from any other web server: what answers `/healthz` with something else is not one.
    @Test func aSuccessThatIsNotThePromisedShapeIsABadResponse() async throws {
        transport.on(
            "GET", "/v1/me", .json(#"{"id": "5f0c1e6a-9b7d-4c3e-8a2f-1b0c9d8e7f6a"}"#), .json("not json"), .status(204))
        for _ in 0..<3 {
            await #expect(throws: RelayError.badResponse) { try await client().me() }
        }
    }

    /// The advice at a first contact is chosen by the system's error code, so it must not be wrapped.
    ///
    /// The scripted transport throws in place of an answer, as `URLSession` does when iOS forbids plain http to a name
    /// that is not local. `RelayClient.send` catches nothing, so the same error reaches the caller. In the app
    /// `Notice.unreachable` then finds the number -1022 in it and tells the user to use https.
    @Test func aNetworkErrorComesThroughAsItIs() async throws {
        transport.on("GET", "/v1/me", .failure(URLError(.appTransportSecurityRequiresSecureConnection)))
        do {
            _ = try await client().me()
            Issue.record("no error")
        } catch {
            #expect((error as? URLError)?.code.rawValue == -1022)
        }
    }

    /// Swift's own and URLSession's. A timeout is neither.
    ///
    /// `RelayClient.ask` calls `isCancellation` before it sends a request again, and the app model does so in its
    /// `catch` blocks. With a wrong no, somebody who has only left a screen would read an error. With a wrong yes, a
    /// relay that does not answer would be passed over in silence.
    @Test func cancellationIsRecognisedInBothItsForms() {
        #expect(isCancellation(CancellationError()))
        #expect(isCancellation(URLError(.cancelled)))
        #expect(!isCancellation(URLError(.timedOut)))
        #expect(!isCancellation(RelayError.badResponse))
    }
}

/// The ask stream. `retryDelays` are zeros unless the test is about them.
struct AskStreamTests {
    private let transport = FakeTransport()
    private let session = UUID(uuidString: "829BDE89-2C30-42EF-A97B-5E75035481CD")!
    private let key = UUID(uuidString: "6F1C2A8E-0000-4000-8000-000000000001")!
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02])
    /// The ask route of `session`, its id in lower case.
    ///
    /// Every test of this suite scripts its relay under this path. If `RelayClient.ask` built another one,
    /// `FakeTransport` would answer 404, as it does for every route it was not told about.
    private var path: String { "/v1/sessions/829bde89-2c30-42ef-a97b-5e75035481cd/asks" }

    /// Starts an ask of two pages on the scripted relay.
    ///
    /// It calls `RelayClient.ask` with the same session, key and photo each time, so a test only names what it is
    /// about. When it returns, a task inside the stream has been started that sends the request. The test reads from
    /// the stream beside that task, or stops reading, and `FakeTransport` shows what was sent.
    ///
    /// - Parameters:
    ///   - deadline: `Int`, in seconds.
    ///   - note: `String?`.
    ///   - delays: `[Duration]`, one before each retry, so their number is the number of retries.
    /// - Returns: `AsyncThrowingStream<AskEvent, Error>`.
    private func ask(deadline: Int = 10, note: String? = nil, delays: [Duration] = [.zero, .zero])
        -> AsyncThrowingStream<AskEvent, Error>
    {
        RelayClient(baseURL: URL(string: "http://mac.local:8000")!, token: Samples.token, transport: transport)
            .ask(
                sessionID: session, jpegs: [jpeg, jpeg], deadline: deadline, key: key, prepMs: 37, note: note,
                retryDelays: delays)
    }

    /// The events by name: what a test needs to compare their order.
    ///
    /// `collect` turns a whole stream into names with it, and the test of a cancelled reader calls it in its own task.
    /// The order is all these tests need; what the events carry is checked in `ContractTests` and `AccountWireTests`.
    /// The `switch` has no `default`, so a new kind of event stops the build here until it has a name.
    ///
    /// - Parameter events: `[AskEvent]`.
    /// - Returns: `[String]`.
    private func names(_ events: [AskEvent]) -> [String] {
        events.map {
            switch $0 {
            case .accepted: "accepted"
            case .answer: "answer"
            case .timeout: "timeout"
            case .review: "review"
            case .done: "done"
            }
        }
    }

    /// Everything the stream yields, and the error it ended with.
    ///
    /// Most tests of this suite script the relay, read the stream of `ask` to its end with it, and then look at two
    /// things: the events, and the requests. When it returns, all attempts and the pauses between them are over. It
    /// hands the error back instead of throwing it, because a test also wants to see which events came before it.
    ///
    /// - Parameter stream: `AsyncThrowingStream<AskEvent, Error>`, read to its end.
    /// - Returns: `(events: [String], error: (any Error)?)`, the events by name; no error when the stream finished.
    private func collect(_ stream: AsyncThrowingStream<AskEvent, Error>) async -> (
        events: [String], error: (any Error)?
    ) {
        var events: [AskEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (names(events), nil)
        } catch {
            return (names(events), error)
        }
    }

    /// The captured stream as far as `accepted` and `answer`.
    ///
    /// With these lines a connection breaks at the moment that matters most: the user can read the answer, and `done`
    /// has not come yet. It is four lines for two events, because the empty lines between them are gone.
    private var startOfAStream: [String] { Array(Samples.askStreamLines.prefix(4)) }

    /// The plain case: one request, and an end without an error.
    ///
    /// `FakeTransport` delivers the lines the Rust relay once sent, and `RelayClient.ask` takes them through
    /// `SSEParser` and `AskEvent.decode`. Most of the later tests take something away from this plain case: the
    /// connection, the end of the stream, the permission, or the reader.
    @Test func yieldsTheEventsOfTheCapturedStreamInOrder() async throws {
        transport.on("POST", path, .stream(Samples.askStreamLines))
        let result = await collect(ask())
        #expect(result.events == ["accepted", "answer", "review", "done"] && result.error == nil)
        #expect(transport.requests.count == 1)
    }

    /// BUILD_PLAN §6 from the phone's side: the headers, the field, the two pages, the closing boundary.
    ///
    /// The stream is read to its end first, then the one request that `FakeTransport` has kept is taken apart. The
    /// boundary is made anew for each ask, so the test reads it from the header and looks for the same one in the body.
    /// On the other side `create_ask` of both relays reads these headers: the key tells whether the ask is known
    /// already, and `X-Client-Prep-Ms` is stored with it.
    @Test func theRequestIsTheContractsMultipartAsk() async throws {
        transport.on("POST", path, .stream(Samples.askStreamLines))
        _ = await collect(ask(deadline: 30))
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST" && request.url?.absoluteString == "http://mac.local:8000" + path)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Samples.token)")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "6f1c2a8e-0000-4000-8000-000000000001")
        #expect(request.value(forHTTPHeaderField: "X-Client-Prep-Ms") == "37")
        #expect(request.timeoutInterval == 75)  // the deadline, the relay's grace, a margin
        let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try #require(type.components(separatedBy: "boundary=").last)
        #expect(type.hasPrefix("multipart/form-data; boundary=AskRelay-"))
        let body = try #require(request.httpBody)
        let text = request.bodyText
        #expect(text.hasPrefix("--\(boundary)\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n30\r\n"))
        #expect(
            text.components(separatedBy: "name=\"images\"; filename=").count == 3
                && text.hasSuffix("\r\n--\(boundary)--\r\n"))
        #expect(body.range(of: jpeg) != nil && !text.contains("name=\"note\""))
    }

    /// A blank one is left out too: the relay then uses its own text.
    ///
    /// Three asks go to the same scripted relay, one after the other, and their bodies are compared at the end. In the
    /// app the note comes from `AskItem.sentNote`: the language and the instruction from the settings, then the words
    /// typed on Try again. The relay gives it to the model in place of its own sentence.
    @Test func theNoteIsSentOnlyWhenThereIsOne() async throws {
        transport.on("POST", path, .stream(Samples.askStreamLines))
        _ = await collect(ask(note: "Answer the question(s) in the photo. Write the explanations in French."))
        _ = await collect(ask(note: " \n"))
        _ = await collect(ask(note: nil))
        let bodies = transport.requests.map(\.bodyText)
        #expect(
            bodies[0].contains(
                "name=\"note\"\r\n\r\nAnswer the question(s) in the photo. Write the explanations in French.\r\n"))
        #expect(!bodies[1].contains("name=\"note\"") && !bodies[2].contains("name=\"note\""))
    }

    /// The same ask, whatever the network does: the relay joins it or replays its answer.
    ///
    /// Two attempts fail before a single event has come, and the third one brings the whole stream. The reader notices
    /// nothing of it: it gets each event once, and no error. The body is built before the first attempt and only sent
    /// again. Should the first request have reached the relay after all, `decide` in the Rust relay finds its ask under
    /// the key and lets the phone read along.
    @Test func aNetworkErrorIsRetriedWithTheSameKeyAndBody() async throws {
        transport.on(
            "POST", path, .failure(URLError(.networkConnectionLost)), .failure(URLError(.timedOut)),
            .stream(Samples.askStreamLines))
        let result = await collect(ask())
        #expect(result.events == ["accepted", "answer", "review", "done"] && result.error == nil)
        let requests = transport.requests
        #expect(requests.count == 3)
        #expect(
            Set(requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }) == [
                "6f1c2a8e-0000-4000-8000-000000000001"
            ])
        // The same bytes, boundary included: the relay joins or replays.
        #expect(Set(requests.map(\.httpBody)).count == 1)
    }

    /// `done` is the end, however the connection closes: the same key again would run a failed ask once more.
    ///
    /// The scripted connection breaks right after the last line. By then `RelayClient.ask` has seen `done` and set
    /// `finished`, so it ends the stream quietly instead of trying again. The test proves it twice: the reader gets no
    /// error, and only one request was made.
    @Test func nothingIsSentAgainAfterDone() async throws {
        transport.on("POST", path, .stream(Samples.askStreamLines, then: .fail(URLError(.networkConnectionLost))))
        let result = await collect(ask())
        #expect(result.events == ["accepted", "answer", "review", "done"] && result.error == nil)
        #expect(transport.requests.count == 1)
    }

    /// The connection drops after the answer. The retry replays from the start: the app sees the answer twice.
    ///
    /// A connection can be lost in two ways, and both are scripted: the stream just ends, or it ends with an error.
    /// `RelayClient.ask` sends the same request again after each. It passes on everything it reads, the repeated events
    /// too. `AskItem.apply` is the one that copes with that: it keeps the time of the first answer and has it spoken
    /// only once.
    @Test func aStreamThatEndsBeforeDoneIsAskedAgainAndReplayed() async throws {
        transport.on(
            "POST", path, .stream(startOfAStream),
            .stream(startOfAStream, then: .fail(URLError(.networkConnectionLost))),
            .stream(Samples.askStreamLines))
        let result = await collect(ask())
        #expect(result.events == ["accepted", "answer", "accepted", "answer", "accepted", "answer", "review", "done"])
        #expect(result.error == nil && transport.requests.count == 3)
    }

    /// The reader gets the system's own error: the app model shows the relay as offline by it.
    ///
    /// Only one reply is scripted, and `FakeTransport` repeats the last one for every further request, so all attempts
    /// fail. The two pauses that `ask` gives by default allow three of them. In the app `AppModel.run` gets the error
    /// then: it marks the relay as offline and the question as failed, and keeps the photos for Try again.
    @Test func threeAttemptsThenTheNetworkErrorIsReported() async throws {
        transport.on("POST", path, .failure(URLError(.notConnectedToInternet)))
        let result = await collect(ask())
        #expect(result.events.isEmpty && (result.error as? URLError)?.code == .notConnectedToInternet)
        #expect(transport.requests.count == 3)
    }

    /// No delay means one attempt. A stream that ends before `done` counts as a lost connection.
    ///
    /// The scripted stream never gets further than the answer, so `RelayClient.ask` tries as often as it may: once
    /// without a pause in the list, five times with four of them. The ten events are the same two, five times over. The
    /// transport has reported no error here; `RelayClient.ask` itself makes one when a stream ends too early.
    @Test func theNumberOfAttemptsFollowsTheDelays() async throws {
        transport.on("POST", path, .stream(startOfAStream))  // never reaches `done`
        let once = await collect(ask(delays: []))
        #expect((once.error as? URLError)?.code == .networkConnectionLost && transport.requests.count == 1)
        let five = await collect(ask(delays: [.zero, .zero, .zero, .zero]))
        #expect(five.events.count == 10 && transport.requests.count == 1 + 5)
    }

    /// 120 and 180 ms: less than 300 ms in all would mean that one was skipped.
    ///
    /// Two attempts fail at once and the third one succeeds, so almost all the time that is measured is waiting. Only
    /// the lower limit is checked, because a busy machine may well take longer. In the app the pauses come from
    /// `AppModel.Timing`, and most other tests set them to nothing.
    @Test func theDelaysAreWaitedBetweenAttempts() async throws {
        transport.on(
            "POST", path, .failure(URLError(.networkConnectionLost)), .failure(URLError(.networkConnectionLost)),
            .stream(Samples.askStreamLines))
        let clock = ContinuousClock()
        let elapsed = await clock.measure { _ = await collect(ask(delays: [.milliseconds(120), .milliseconds(180)])) }
        #expect(elapsed >= .milliseconds(300) && transport.requests.count == 3)
    }

    /// The relay has answered: what to do about a 404, a 401 or a 429 is the app model's decision.
    ///
    /// An unknown session is tried on the usual transport, a token that is no longer good and a busy relay on a second
    /// one. A refusal comes as lines as well: `RelayClient.ask` sees the status, gathers the body and lets `refusal`
    /// read it, as for any other route. What follows is up to `AppModel.run`. After a 404 it opens a new session, after
    /// a 401 it asks `GET /v1/me`, and only then the same key goes out again.
    @Test func aRefusalIsNotRetried() async throws {
        transport.on("POST", path, .status(404, detail: "unknown session"))
        let unknown = await collect(ask())
        #expect(unknown.events.isEmpty && unknown.error as? RelayError == .http(404, "unknown session"))
        #expect(transport.requests.count == 1)

        let other = FakeTransport()
        other.on(
            "POST", path, .status(401, detail: "missing or invalid token"),
            .json(#"{"detail": "Slow down.", "code": "busy"}"#, status: 429, headers: ["Retry-After": "3"]))
        let client = RelayClient(baseURL: URL(string: "http://mac.local:8000")!, token: "stale", transport: other)
        let stale = await collect(
            client.ask(
                sessionID: session, jpegs: [jpeg], deadline: 5, key: key, prepMs: 0, retryDelays: [.zero, .zero]))
        let busy = await collect(
            client.ask(
                sessionID: session, jpegs: [jpeg], deadline: 5, key: key, prepMs: 0, retryDelays: [.zero, .zero]))
        #expect(stale.error as? RelayError == .http(401, "missing or invalid token"))
        #expect(busy.error as? RelayError == .api(status: 429, code: "busy", detail: "Slow down.", retryAfter: 3))
        #expect(other.requests.count == 2)
    }

    /// It comes as a `URLError`, and every other `URLError` is retried.
    ///
    /// `FakeTransport` throws the error that `URLSession` gives when its task was cancelled. `RelayClient.ask` asks
    /// `isCancellation` before it looks at the kind of the error, and the test protects this order. In the app
    /// `AppModel.run` then only makes room for the next question and shows nothing.
    @Test func aCancelFromTheTransportIsNotRetried() async throws {
        transport.on("POST", path, .failure(URLError(.cancelled)))
        let result = await collect(ask())
        #expect((result.error as? URLError)?.code == .cancelled && transport.requests.count == 1)
    }

    /// The answer is out, the review is still streaming, and the app stops listening (the relay changed, the app
    /// model went away).
    ///
    /// The scripted stream stays open after the answer, as a real one does while the model writes the review. A second
    /// task reads it and gives a sign once the answer is there, and only then the test cancels that task. The cancel
    /// has to travel: the reader stops, the stream ends, the task inside `RelayClient.ask` is cancelled, and the
    /// transport sees its lines closed. `waitUntil` watches for that last step, and a short pause after it shows that
    /// no second request follows.
    @Test func cancellingTheReaderStopsTheStreamWithoutAnotherRequest() async throws {
        transport.on("POST", path, .stream(startOfAStream, then: .hang))
        let stream = ask()
        let answered = AsyncStream.makeStream(of: Void.self)
        let reader = Task {
            var events: [AskEvent] = []
            for try await event in stream {
                events.append(event)
                if case .answer = event { answered.continuation.yield() }
            }
            return names(events)
        }
        for await _ in answered.stream { break }  // the reader has the answer and now waits on the open stream
        #expect(transport.requests.count == 1 && transport.closedStreams == 0)
        reader.cancel()
        #expect(try await reader.value == ["accepted", "answer"])  // the stream just ends for a cancelled reader
        try await waitUntil { transport.closedStreams == 1 }  // the request was let go of
        try await Task.sleep(for: .milliseconds(100))
        #expect(transport.requests.count == 1)  // and not made again
    }

    /// A wait of thirty seconds ends at once, and nothing is sent after it.
    ///
    /// The first attempt fails at once, so `RelayClient.ask` is asleep before its second one when the test cancels the
    /// reader. No request is open in that moment that could be stopped. The sleep ends early, the loop comes to
    /// `Task.checkCancellation`, and nothing is sent. The clock shows that nobody has waited the thirty seconds, and
    /// the number of requests that there was no second attempt.
    @Test func cancellingDuringTheWaitBeforeARetryStopsThere() async throws {
        transport.on("POST", path, .failure(URLError(.networkConnectionLost)))
        let stream = ask(delays: [.seconds(30), .seconds(30)])
        let reader = Task { await collect(stream) }
        try await waitUntil { transport.requests.count == 1 }
        reader.cancel()
        let clock = ContinuousClock()
        let waited = await clock.measure { _ = await reader.value }
        try await Task.sleep(for: .milliseconds(100))
        #expect(waited < .seconds(5) && transport.requests.count == 1)
    }

    /// Nobody calls cancel here: losing the last reference has to be enough.
    ///
    /// The test takes one event and leaves the block, and with it the iterator and the stream are gone. Swift then ends
    /// the stream by itself, and the handler `onTermination` in `RelayClient.ask` cancels the task that is still
    /// reading from the transport. `waitUntil` sees that its lines were closed.
    @Test func droppingTheStreamUnreadCancelsItsRequest() async throws {
        transport.on("POST", path, .stream(startOfAStream, then: .hang))
        do {
            var iterator = ask().makeAsyncIterator()
            _ = try await iterator.next()
        }
        try await waitUntil { transport.closedStreams == 1 }
        #expect(transport.requests.count == 1)
    }

    /// Polls for two seconds at most, then fails the test.
    ///
    /// The tests about a cancel need it, because a cancel travels through several tasks and nobody reports when it has
    /// arrived. It looks, sleeps for 5 ms and looks again, and in that time those tasks can go on. If the time runs
    /// out, the expectation at its end fails and shows that the condition never came true.
    ///
    /// - Parameter condition: `() -> Bool`.
    /// - Throws: `CancellationError` when the test itself is cancelled.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition())
    }
}
