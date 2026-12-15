//  RelayClient.swift — every endpoint the app calls (docs/BUILD_PLAN.md §6), over HTTPTransport.
//  The token is optional: the sign-in routes are called before there is one.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// One relay and the calls the app makes to it.
///
/// They fail alike: `RelayError` when the relay refused or sent something unexpected, `URLError` when it was not
/// reached. A cancelled task throws one of the two errors `isCancellation` knows.
struct RelayClient: Sendable {
    let baseURL: URL
    let token: String?
    let transport: any HTTPTransport

    // MARK: Requests and replies

    /// Makes a request to this relay, with the token when there is one.
    ///
    /// Every call of this file starts with it, except `health`, which needs no token and has a time limit of its own.
    /// `ask` takes the finished request and adds the photos and its own headers. Nothing leaves the phone here: the
    /// result is a plain value that `send` or `ask` hands to the transport.
    ///
    /// - Parameters:
    ///   - method: `String`, "GET", "POST" or "PATCH".
    ///   - path: `String`, below the base URL, without a slash in front.
    ///   - json: `Data?`, the body, nil for none.
    ///   - signedIn: `Bool`, false for the routes of signing in (`v1/auth/…`): an old token is never sent along.
    /// - Returns: `URLRequest`
    private func request(_ method: String, _ path: String, json: Data? = nil, signedIn: Bool = true) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        if signedIn, let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = json
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Sends a request and returns the body of its reply.
    ///
    /// Every reply that comes in one piece passes through here; only the stream of `ask` takes another way.
    /// `HTTPTransport.data` does the work, with `URLSessionTransport` on a phone and `FakeTransport` in the tests. The
    /// caller gives the body to `decode`, or ignores it as `warm` and `endSession` do. None of this runs on the main
    /// actor, where the screens live, so they stay free while `AppModel` waits for the result.
    ///
    /// - Parameter request: `URLRequest`
    /// - Returns: `Data`, empty for a 204.
    /// - Throws: `RelayError` for a status that is not 2xx, see `refusal`.
    private func send(_ request: URLRequest) async throws -> Data {
        let (data, http) = try await transport.data(for: request)
        guard (200..<300).contains(http.statusCode) else { throw Self.refusal(http, body: data) }
        return data
    }

    /// Sends a JSON object of text fields and reads the DTO that comes back.
    ///
    /// `[:]` sends `{}`, which the account routes read like an empty body.
    ///
    /// The calls that send fields and expect an answer use it: `createSession`, every way to sign in, and the changes
    /// to the account. It joins four steps in their order: `json` writes the body, `request` adds the address and,
    /// where it belongs, the token, the other `send` carries it, and `decode` reads the reply. A caller only names its
    /// route, its fields and the type it wants back.
    ///
    /// - Parameters:
    ///   - method: `String`
    ///   - path: `String`, below the base URL, without a slash in front.
    ///   - fields: `[String: String?]`, a nil one is left out (see `optional`).
    ///   - signedIn: `Bool`, false for the routes of signing in.
    /// - Returns: `Reply`, the type the caller names.
    /// - Throws: `RelayError` for a refusal, or a reply of another shape.
    private func send<Reply: Decodable>(
        _ method: String, _ path: String, _ fields: [String: String?],
        signedIn: Bool = true
    ) async throws -> Reply {
        let json = try Self.json(fields)
        return try Self.decode(Reply.self, from: try await send(request(method, path, json: json, signedIn: signedIn)))
    }

    /// Writes a JSON object of text fields.
    ///
    /// The `send` for fields uses it, and `deleteAccount` directly, because no body comes back there that could be
    /// decoded. The names of the fields go out as the callers write them, already in the spelling of the relay.
    ///
    /// - Parameter fields: `[String: String?]`, a nil one is left out.
    /// - Returns: `Data`
    /// - Throws: `EncodingError`, which text fields never cause.
    private static func json(_ fields: [String: String?]) throws -> Data {
        try JSONEncoder().encode(fields.compactMapValues { $0 })
    }

    /// Turns an empty text field into no value, for a field the route can do without.
    ///
    /// `createSession` asks it about the subject and the locale, `ask` about the note, and the sign-in calls about an
    /// invite code, a name or a verifier. Where it gives nil, `json` leaves the field out. The relay then sees a field
    /// that was not sent, which means something else to it than an empty one.
    ///
    /// - Parameter text: `String?`
    /// - Returns: `String?`, nil for an empty text.
    private static func optional(_ text: String?) -> String? {
        text?.isEmpty == false ? text : nil
    }

    /// Says what a reply that is not 2xx means.
    ///
    /// The account routes answer `{"detail", "code"}` → `.api`; the others `{"detail"}` → `.http` (FastAPI's own 422
    /// has a list there: no text). `code` is optional: the front door's 502, FastAPI's 404 / 405 and a text/plain 500
    /// have none, also on an account route. The status is always there (`RelayError.status`).
    ///
    /// `send` calls it for a reply in one piece, and `ask` after it has collected the short body of a refusal. The
    /// error then travels up to `AppModel`, where `authorized` and `run` go by its status and `SignInError` by its
    /// code.
    ///
    /// - Parameters:
    ///   - http: `HTTPURLResponse`, for its status and its `Retry-After`.
    ///   - body: `Data`, JSON or anything else.
    /// - Returns: `RelayError`
    static func refusal(_ http: HTTPURLResponse, body: Data) -> RelayError {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let detail = object?["detail"] as? String ?? ""
        guard let code = object?["code"] as? String, !code.isEmpty else { return .http(http.statusCode, detail) }
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) }
        return .api(status: http.statusCode, code: code, detail: detail, retryAfter: retryAfter)
    }

    /// Reads the body of a 2xx reply.
    ///
    /// It gets the body that `send` has just returned, in `health`, `me`, `sessions` and all the others that read a
    /// reply. `Wire.decoder` turns the relay's names with underscores into ours. A reply that does not fit becomes
    /// `badResponse`, and the user reads one plain sentence about it.
    ///
    /// - Parameters:
    ///   - type: `T.Type`, the DTO the route promises.
    ///   - data: `Data`, JSON.
    /// - Returns: `T`
    /// - Throws: `RelayError.badResponse`: a 2xx reply of another shape is the relay's fault, not a decoding detail to
    ///   show.
    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let value = try? Wire.decoder.decode(type, from: data) else { throw RelayError.badResponse }
        return value
    }

    /// Writes an id for a path or a header, in lower case as the relays write theirs.
    ///
    /// `ask` writes the session with it and also the Idempotency-Key, which marks every try of one question as the same
    /// ask. `endSession` and `sessionDetail` write the session with it, `questionImage` the question. Swift writes a
    /// UUID in capitals, so without this the phone and the relay would spell the same id in two ways.
    ///
    /// - Parameter id: `UUID`
    /// - Returns: `String`
    private static func path(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    /// Cuts a text to what the relay takes. It refuses a longer value with a 422, which would stop every ask.
    ///
    /// `createSession` cuts the label of the phone, the subject and the locale with it, and `search` the words to look
    /// for. `AppSettings.clean` has cut the subject before, so for that one this is only a safeguard. Where both are
    /// needed `trimmed` goes first, so that spaces do not use up the room.
    ///
    /// - Parameters:
    ///   - text: `String`
    ///   - limit: `Int`, in Unicode scalars, as the relays count.
    /// - Returns: `String`
    private static func clipped(_ text: String, to limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    /// Strips the white space around a text.
    ///
    /// White space goes first, before `createSession`, `ask` and `search` cut a text or ask whether anything is left of
    /// it. A note of nothing but spaces is then not sent, and a search for spaces never reaches the relay.
    ///
    /// - Parameter text: `String?`
    /// - Returns: `String`, empty for nil.
    private static func trimmed(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Relay and session

    /// Asks who answers at this address, and times it. No token needed. Four seconds without a reply are a failure.
    ///
    /// `AppModel.greet` asks it before anything is known about an address, and `AppModel.refreshStatus` to see whether
    /// the relay in use is there. On the Mac the Rust relay answers in `healthz`, on an iPad `RelayCore.handle`, and
    /// both do so before they look at any token. A good reply therefore means that the relay is there, not that this
    /// phone is signed in. The measured time is what the screens show beside the relay's name.
    ///
    /// - Returns: `(health: Health, ms: Int)`, the relay's name and kind, and the round trip in milliseconds.
    /// - Throws: `URLError` when nothing answered, `RelayError` when what answered is not a relay.
    func health() async throws -> (health: Health, ms: Int) {
        let start = ContinuousClock.now
        var request = URLRequest(url: baseURL.appending(path: "healthz"))
        request.timeoutInterval = 4
        let data = try await send(request)
        let elapsed = ContinuousClock.now - start
        return (try Self.decode(Health.self, from: data), Int(elapsed / .milliseconds(1)))
    }

    /// Keeps the phone → relay and relay → provider connections open. Failures don't matter.
    ///
    /// The task that `AppModel.prepare` has started calls it at once and then every 25 seconds, until `AppModel.pause`
    /// cancels that task. In the Rust relay `warm` reads the user from the database again and, when Claude is the
    /// model, keeps the connection to it open, so the next ask waits for neither. An iPad in Relay mode answers and
    /// does nothing more. A refused token is not noticed here: the next ask finds out.
    func warm() async {
        _ = try? await send(request("POST", "v1/warm"))
    }

    /// Opens the session the next asks belong to.
    ///
    /// Only `AppModel.ensureSession` opens sessions: before the first tap as a rule, or right before an ask when there
    /// is none yet. In the Rust relay `create_session` stores the session in the database and keeps a copy in memory,
    /// so that the first ask has nothing to look up. An iPad only remembers the id, and ignores the subject. The reply
    /// fills the settings screens with the time limits and the models.
    ///
    /// - Parameters:
    ///   - deviceLabel: `String`, what the relay's history calls this phone, cut to 100 characters. An empty one is
    ///     sent as "iPhone".
    ///   - subject: `String?`, goes into the model's prompt for every ask of the session, cut to 200 characters. Sent
    ///     only when not empty.
    ///   - locale: `String`, the phone's, such as "fr_FR", cut to 20 characters. Sent only when not empty.
    /// - Returns: `SessionInfo`, its id, the time limits and the model of each.
    func createSession(deviceLabel: String, subject: String?, locale: String) async throws -> SessionInfo {
        let label = Self.clipped(Self.trimmed(deviceLabel), to: 100)
        return try await send(
            "POST", "v1/sessions",
            [
                "device_label": label.isEmpty ? "iPhone" : label,
                "subject": Self.optional(Self.clipped(Self.trimmed(subject), to: 200)),
                "locale": Self.optional(Self.clipped(locale, to: 20)),
            ])
    }

    /// Ends a session. The relay's summary of it is not read, and a failure doesn't matter.
    ///
    /// `AppModel.newSession` and `AppModel.signOut` start it in a task of its own and do not wait for it. On the Mac
    /// `end_session` in the Rust relay notes the end, on an iPad `RelayCore` does; a new ask in that session is refused
    /// from then on. If this call gets lost the session just stays open, and the history shows it all the same.
    ///
    /// - Parameter sessionID: `UUID`
    func endSession(_ sessionID: UUID) async {
        _ = try? await send(request("POST", "v1/sessions/\(Self.path(sessionID))/end"))
    }

    // MARK: The ask

    /// Sends one ask and streams its events.
    ///
    /// Network errors are retried with the same key, so the relay joins the running ask or replays the one it has
    /// answered. Dropping the stream cancels the request.
    ///
    /// `AppModel.run` shows the events of this stream, while `AppModel.resendPhotos` uses the same call only to hand
    /// over photos again. The request is complete before the stream is returned, and it leaves in a task of its own,
    /// away from the main actor, so the screens stay free during the upload. On the Mac `create_ask` in the Rust relay
    /// takes it in, on an iPad `RelayCore.handle`. Each line of the reply goes through `SSEParser.feed` and
    /// `AskEvent.decode`, and an event is handed on the moment its line is there. When the reader goes away,
    /// `onTermination` cancels the task and the connection with it; the relay still finishes the ask.
    ///
    /// - Parameters:
    ///   - sessionID: `UUID`
    ///   - jpegs: `[Data]`, the pages, 1 to 4.
    ///   - deadline: `Int`, the time limit in seconds.
    ///   - key: `UUID`, the Idempotency-Key: the same for every retry of this ask.
    ///   - prepMs: `Int`, milliseconds from the tap until the photos were ready to send. The relay stores them.
    ///   - note: `String?`, replaces the model's user text ("Answer the question(s) in the photo."): see `AskNote`.
    ///   - retryDelays: `[Duration]`, the wait before each further attempt: two of them make three attempts.
    /// - Returns: `AsyncThrowingStream<AskEvent, Error>`, ends after `done`, or throws a refusal at once and a network
    ///   error when no attempt is left.
    func ask(
        sessionID: UUID, jpegs: [Data], deadline: Int, key: UUID, prepMs: Int, note: String? = nil,
        retryDelays: [Duration] = [.milliseconds(400), .milliseconds(1500)]
    ) -> AsyncThrowingStream<AskEvent, Error> {
        let boundary = "AskRelay-\(UUID().uuidString)"
        var fields = ["deadline_s": String(deadline)]
        if let note = Self.optional(Self.trimmed(note)) { fields["note"] = note }
        var request = request("POST", "v1/sessions/\(Self.path(sessionID))/asks")
        request.timeoutInterval = TimeInterval(deadline) + 45  // deadline + the relay's grace + margin
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.path(key), forHTTPHeaderField: "Idempotency-Key")
        request.setValue(String(prepMs), forHTTPHeaderField: "X-Client-Prep-Ms")
        request.httpBody = multipartBody(boundary: boundary, images: jpegs, fields: fields)
        let prepared = request

        return AsyncThrowingStream { continuation in
            let task = Task {
                var attempt = 0
                var finished = false
                while true {
                    attempt += 1
                    do {
                        try Task.checkCancellation()
                        let (http, lines) = try await transport.lines(for: prepared)
                        guard http.statusCode == 200 else {
                            var body = ""
                            for try await line in lines {
                                body += line + "\n"
                                if body.utf8.count > 65_536 { break }  // a refusal is one short line of JSON
                            }
                            throw Self.refusal(http, body: Data(body.utf8))
                        }
                        var parser = SSEParser()
                        for try await line in lines {
                            guard let (name, data) = parser.feed(line),
                                let event = AskEvent.decode(name: name, data: data)
                            else { continue }
                            continuation.yield(event)
                            if case .done = event { finished = true }
                        }
                        if finished {
                            continuation.finish()
                            return
                        }
                        // A cancelled task ends the line stream without an error: that is not a lost connection.
                        try Task.checkCancellation()
                        throw URLError(.networkConnectionLost)  // the stream ended before `done`
                    } catch {
                        // `done` was read: how the connection ends says nothing more. The same key again would run a
                        // failed ask once more.
                        if finished {
                            continuation.finish()
                            return
                        }
                        // Retried: network errors only, while attempts are left. Never a cancel, never a refusal.
                        guard !isCancellation(error), error is URLError, attempt <= retryDelays.count else {
                            continuation.finish(throwing: error)
                            return
                        }
                        try? await Task.sleep(for: retryDelays[attempt - 1])
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: History (the Mac relay; Relay mode has the session detail only)

    /// Fetches one session with its asks, oldest first, and their reviews.
    ///
    /// The History tab needs it for a session that is opened, in `AppModel.loadSession`, and for the one in progress
    /// when the relay has no list, in `AppModel.loadCurrentSession`. The Rust relay answers it itself, in
    /// `get_session`, and an iPad from the asks it has kept. So it works without the Python relay, unlike the list and
    /// the search.
    ///
    /// - Parameter sessionID: `UUID`
    /// - Returns: `SessionDetail`
    /// - Throws: `RelayError` with status 404 for a session that is unknown to the relay, or another user's.
    func sessionDetail(_ sessionID: UUID) async throws -> SessionDetail {
        try Self.decode(SessionDetail.self, from: try await send(request("GET", "v1/sessions/\(Self.path(sessionID))")))
    }

    /// Lists this user's sessions, those without an ask left out.
    ///
    /// The list of the History tab comes from here, for `AppModel.reloadHistory`. The Rust relay has no such route of
    /// its own: its `proxy` passes the request on to `list_sessions` in the Python relay. When that program is not
    /// running a 502 comes back, and `AppModel.historyNotice` explains it. On a 404 the app falls back to the session
    /// in progress.
    ///
    /// - Returns: `[SessionSummary]`, newest first, at most 50.
    /// - Throws: `RelayError` with status 404 or 405 from a relay without this list, such as Relay mode.
    func sessions() async throws -> [SessionSummary] {
        try Self.decode([SessionSummary].self, from: try await send(request("GET", "v1/sessions")))
    }

    /// Finds past questions by meaning. An empty query asks nothing and finds nothing.
    ///
    /// The words come from the search field through `AppModel.search`, which takes the usual five hits. The Rust relay
    /// passes the request on, and `search` in the Python relay turns the words into numbers that stand for their
    /// meaning and looks for the nearest questions. `formEncoded` writes the query, because a plus or an ampersand in
    /// the words would otherwise change it on the way.
    ///
    /// - Parameters:
    ///   - query: `String`, cut to 500 characters.
    ///   - limit: `Int`, how many at most, kept between 1 and 50.
    /// - Returns: `[SearchHit]`, the nearest first.
    /// - Throws: `RelayError` with a 5xx status while the Python relay, which searches, is not running, 404 from Relay
    ///   mode.
    func search(_ query: String, limit: Int = 5) async throws -> [SearchHit] {
        let text = Self.clipped(Self.trimmed(query), to: 500)
        var request = request("GET", "v1/search")
        let fields = formEncoded([("q", text), ("k", String(min(max(limit, 1), 50)))])
        guard !text.isEmpty, let path = request.url?.absoluteString, let url = URL(string: path + "?" + fields) else {
            return []
        }
        request.url = url
        return try Self.decode([SearchHit].self, from: try await send(request))
    }

    /// Fetches the photo a question was read from.
    ///
    /// ponytail: the first page of its ask only, the route has no page parameter. A question read from page 2 shows
    /// page 1; the upgrade is `?page=N` on the relay and a page count in the ask.
    ///
    /// When the user wants to see the picture of a past question, `AppModel.photo` asks for it here. The Rust relay
    /// passes the request on to `question_image` in the Python relay, and that reads the JPEG from the photo store. The
    /// app itself never talks to that store.
    ///
    /// - Parameter questionID: `UUID`
    /// - Returns: `Data`, JPEG.
    /// - Throws: `RelayError` with status 404 for a question that is unknown, or was stored without a photo.
    func questionImage(_ questionID: UUID) async throws -> Data {
        try await send(request("GET", "v1/questions/\(Self.path(questionID))/image"))
    }

    // MARK: Signing in (no token yet)

    /// Asks what this relay lets a user sign in with.
    ///
    /// At a first contact `AppModel.reach` asks this right after `greet`; for a saved relay without a token
    /// `loadSignInConfig` does. `auth_config` in the Python relay answers, and `SignInView` shows its buttons by that.
    /// An iPad in Relay mode answers 401, because only `/healthz` is open there without a token, and the screen then
    /// says that a pairing code is the only way in.
    ///
    /// - Returns: `AuthConfig`
    /// - Throws: `RelayError` with status 401, 404 or 405 from a relay without accounts.
    func authConfig() async throws -> AuthConfig {
        try Self.decode(AuthConfig.self, from: try await send(request("GET", "v1/auth/config", signedIn: false)))
    }

    /// Fetches the nonce an Apple or Google sign-in is bound to.
    ///
    /// The provider gets `SignInSupport.nonceHash` of it, the relay gets the nonce itself back with the ID token. It
    /// works once.
    ///
    /// `refreshChallenge` fetches one for the Apple button before it is tapped, because Apple's sheet needs the hash
    /// from the start. `signInWithGoogle` fetches its own at the beginning of each attempt. `challenge` in the Python
    /// relay signs this random text and stores nothing; the relay recognises its own signature when the text comes
    /// back.
    ///
    /// - Returns: `AuthChallenge`
    func authChallenge() async throws -> AuthChallenge {
        try await send("POST", "v1/auth/challenge", [:], signedIn: false)
    }

    /// Signs in with a password.
    ///
    /// `signInWithEmail` has looked at the form of the email before, and `attemptSignIn` runs this in its task.
    /// `email_login` in the Python relay checks the password and answers with a token. `finishSignIn` stores that and
    /// opens the session, while a refusal becomes the line under the form.
    ///
    /// - Parameters:
    ///   - email: `String`
    ///   - password: `String`
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the code `invalid_credentials`, `account_disabled`, `too_many_attempts` or
    ///   `busy`.
    func signIn(email: String, password: String) async throws -> AuthResult {
        try await send("POST", "v1/auth/email/login", ["email": email, "password": password], signedIn: false)
    }

    /// Creates an account with a password, and signs in to it.
    ///
    /// `AppModel.signUp` calls it once the name, the email and the password have passed the checks on the phone. Where
    /// the relay wants an invite code, `email_signup` in the Python relay uses it up in the same step in which it
    /// writes the account, so a sign-up that fails does not cost the code. The reply brings a token like any sign-in,
    /// and `finishSignIn` goes on from there.
    ///
    /// - Parameters:
    ///   - name: `String`
    ///   - email: `String`
    ///   - password: `String`
    ///   - inviteCode: `String?`, printed on the Mac (`app.account invite`). It works once. nil where none is needed.
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the code `invite_required`, `invite_invalid`, `email_in_use`, `invalid_email`,
    ///   `invalid_name`, `weak_password` or `busy`.
    func signUp(name: String, email: String, password: String, inviteCode: String?) async throws -> AuthResult {
        try await send(
            "POST", "v1/auth/email/signup",
            ["name": name, "email": email, "password": password, "invite_code": Self.optional(inviteCode)],
            signedIn: false)
    }

    /// Sets a new password with a code from the Mac, and signs in. Every earlier token of the account and its passkeys
    /// stop working.
    ///
    /// The code was typed by the user or came in a link, and `AppModel.resetPassword` sends it with the new password.
    /// `email_reset` in the Python relay checks the code, stores the password and answers like a sign-in.
    /// `finishSignIn` then keeps the token, and the phone is signed in again.
    ///
    /// - Parameters:
    ///   - email: `String`
    ///   - code: `String`, the reset code printed on the Mac (`app.account reset <email>`).
    ///   - newPassword: `String`
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the code `code_invalid`, `weak_password`, `account_disabled` or `busy`.
    func resetPassword(email: String, code: String, newPassword: String) async throws -> AuthResult {
        try await send(
            "POST", "v1/auth/email/reset", ["email": email, "code": code, "password": newPassword], signedIn: false)
    }

    /// Signs in with what Apple's sheet returned.
    ///
    /// The nonce is spent once the relay has verified the token, also when it then refuses the account: after
    /// `invite_required` the next attempt needs a new nonce and a new token.
    ///
    /// The method of the same name in `AppModel` calls it after Apple's sheet has closed with a token. `apple` in the
    /// Python relay checks Apple's signature and the nonce, and at the first sign-in makes the account when an invite
    /// code came along. If the sign-in screen stays up afterwards, `refreshChallenge` fetches the next nonce.
    ///
    /// - Parameters:
    ///   - identityToken: `String`, Apple's signed statement of who this is.
    ///   - nonce: `String`, the relay's, as `authChallenge` gave it.
    ///   - name: `String?`, what Apple hands over on the first sign-in only.
    ///   - inviteCode: `String?`, for a new account, where the relay wants one.
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the code `provider_disabled`, `provider_unavailable`, `invalid_token`,
    ///   `nonce_invalid`, `invite_required`, `invite_invalid`, `email_in_use` or `account_disabled`.
    func signInWithApple(identityToken: String, nonce: String, name: String? = nil, inviteCode: String? = nil)
        async throws -> AuthResult
    {
        try await send(
            "POST", "v1/auth/apple",
            [
                "identity_token": identityToken, "nonce": nonce, "name": Self.optional(name),
                "invite_code": Self.optional(inviteCode),
            ], signedIn: false)
    }

    /// Signs in with the ID token Google gave for the authorization code. The nonce is spent as with Apple.
    ///
    /// This is the last step of a longer way in `AppModel`: the nonce from `authChallenge`, Google's page in the web
    /// sign-in sheet, and then a request to Google's server that trades the code for this token. `google` in the Python
    /// relay checks the token and the nonce. The relay never sees the code, and Google never sees the nonce itself,
    /// only its hash, a kind of fingerprint.
    ///
    /// - Parameters:
    ///   - idToken: `String`, from `GoogleSignIn.idToken(inTokenReply:)`.
    ///   - nonce: `String`, the relay's, as `authChallenge` gave it.
    ///   - inviteCode: `String?`, for a new account, where the relay wants one.
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the codes of `signInWithApple`.
    func signInWithGoogle(idToken: String, nonce: String, inviteCode: String? = nil) async throws -> AuthResult {
        try await send(
            "POST", "v1/auth/google", ["id_token": idToken, "nonce": nonce, "invite_code": Self.optional(inviteCode)],
            signedIn: false)
    }

    /// Trades a one-time app code for a token. A wrong verifier uses the code up too.
    ///
    /// Two ways lead here: `AppModel.reach` with the code of a QR link, and `AppModel.signInOnPage` with the code that
    /// the relay's page has handed back in the web sign-in sheet. `exchange` in the Python relay uses the code up as
    /// soon as it looks at it, so nobody gets a second guess at the verifier. What comes back is an ordinary sign-in,
    /// and `finishSignIn` takes over.
    ///
    /// - Parameters:
    ///   - code: `String`, from the relay's page: its redirect, or its QR code.
    ///   - verifier: `String?`, the PKCE verifier after the web sign-in sheet, nil for the code of a QR.
    /// - Returns: `AuthResult`
    /// - Throws: `RelayError.api` with the code `code_invalid` or `account_disabled`.
    func exchange(code: String, verifier: String? = nil) async throws -> AuthResult {
        try await send(
            "POST", "v1/auth/exchange", ["code": code, "verifier": Self.optional(verifier)], signedIn: false)
    }

    // MARK: The account (token)

    /// Fetches the account behind the token.
    ///
    /// `AppModel.refreshAccount` reads the account with it for the settings. `AppModel.verdict` uses it to ask about a
    /// token: it sends the refused one again and only looks at the status. On the Mac the Python relay answers, even
    /// when it was the Rust relay that had refused.
    ///
    /// - Returns: `Account`
    /// - Throws: `RelayError` with status 401 when the token is no longer good, 404 or 405 from a relay without
    ///   accounts.
    func me() async throws -> Account {
        try Self.decode(Account.self, from: try await send(request("GET", "v1/me")))
    }

    /// Changes the user's name.
    ///
    /// `SignInRules.name` has let the name pass when `AppModel.rename` sends it with this. `rename` in the Python relay
    /// stores it and sends the whole account back, which then takes the place of the old one in the app.
    ///
    /// - Parameter name: `String`, 1 to 80 characters.
    /// - Returns: `Account`, with the new name.
    /// - Throws: `RelayError.api` with the code `invalid_name`.
    func rename(to name: String) async throws -> Account {
        try await send("PATCH", "v1/me", ["name": name])
    }

    /// Changes the password. The old token, on every device and in the web page, is dead after it.
    ///
    /// `AppModel.changePassword` calls it inside `authorized`. `change_password` in the Python relay checks the current
    /// password first and then raises the number that the user's tokens are signed with, so the older ones stop
    /// working. That is why the reply brings a new token, which `AppModel.setToken` stores at once.
    ///
    /// - Parameters:
    ///   - current: `String`
    ///   - new: `String`
    /// - Returns: `AuthResult`, with the new token.
    /// - Throws: `RelayError.api` with the code `wrong_password`, `weak_password`, `no_password`, `too_many_attempts`
    ///   or `busy`.
    func changePassword(current: String, new: String) async throws -> AuthResult {
        try await send("POST", "v1/me/password", ["current_password": current, "new_password": new])
    }

    /// Ends every token of the account, this phone's included.
    ///
    /// This is how `AppModel.signOutEverywhere` reaches the other devices. `rotate` in the Python relay raises the
    /// number that goes into the signature of the user's tokens, and the older ones stop working, on the Rust relay
    /// after 30 seconds at the latest. The new token in the reply is not used, because this phone signs out as well.
    ///
    /// - Returns: `AuthResult`, with the one new token.
    func rotateToken() async throws -> AuthResult {
        try await send("POST", "v1/me/tokens/rotate", [:])
    }

    /// Deletes the account with its sessions, questions and photos.
    ///
    /// When this returns, `AppModel.deleteAccount` takes the relay off the phone. The Python relay deletes the rows
    /// first and the photos after them, then answers without a body. There is nothing to decode, so it goes to the
    /// plain `send` with a body from `json`.
    ///
    /// - Parameter currentPassword: `String?`, required when the account has one (`Account.hasPassword`).
    /// - Throws: `RelayError.api` with the code `wrong_password`, `too_many_attempts` or `busy`.
    func deleteAccount(currentPassword: String? = nil) async throws {
        _ = try await send(
            request("POST", "v1/me/delete", json: try Self.json(["current_password": Self.optional(currentPassword)])))
    }

    /// Makes a one-time code that signs in somewhere else as this account.
    ///
    /// No screen of the app calls it today: the relay's own page asks for these codes, in `backToApp` and in `showQr`.
    /// It completes the calls for the account, and `RelayClientTests` checks what it would send.
    ///
    /// - Parameter challenge: `String?`, a PKCE challenge makes a 60 s code for the web sign-in sheet. nil makes one of
    ///   120 s, with the link and QR that sign another device (or the relay's page) in.
    /// - Returns: `AppCode`
    /// - Throws: `RelayError.api` with the code `invalid_request` for a challenge that is not one.
    func appCode(challenge: String? = nil) async throws -> AppCode {
        try await send("POST", "v1/me/app-code", ["challenge": Self.optional(challenge)])
    }
}
