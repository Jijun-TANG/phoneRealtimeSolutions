//  RelayClient.swift — every endpoint the app calls (docs/BUILD_PLAN.md §6), over HTTPTransport.
//  The token is optional: the sign-in routes are called before there is one.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct RelayClient: Sendable {
    let baseURL: URL
    let token: String?
    let transport: any HTTPTransport

    // MARK: Requests and replies

    /// `signedIn: false` for the routes that make a token: an old one is never sent along.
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

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, http) = try await transport.data(for: request)
        guard (200..<300).contains(http.statusCode) else { throw Self.refusal(http, body: data) }
        return data
    }

    /// A JSON object of text fields in, a DTO out. A nil field is left out (see `optional`); the
    /// account routes want a JSON object even when it has no field, so `[:]` sends `{}`.
    private func send<Reply: Decodable>(_ method: String, _ path: String, _ fields: [String: String?],
                                        signedIn: Bool = true) async throws -> Reply {
        let json = try Self.json(fields)
        return try Self.decode(Reply.self, from: try await send(request(method, path, json: json, signedIn: signedIn)))
    }

    private static func json(_ fields: [String: String?]) throws -> Data {
        try JSONEncoder().encode(fields.compactMapValues { $0 })
    }

    /// A field the route can do without: an empty text field is no value.
    private static func optional(_ text: String?) -> String? {
        text?.isEmpty == false ? text : nil
    }

    /// What a non-2xx reply becomes. The account routes answer `{"detail", "code"}` → `.api`;
    /// the others `{"detail"}` → `.http`, as before (FastAPI's own 422 has a list there: no text).
    /// `code` is optional: the front door's 502, FastAPI's 404 / 405 and a text/plain 500 have
    /// none, also on an account route. The status is always there (`RelayError.status`).
    static func refusal(_ http: HTTPURLResponse, body: Data) -> RelayError {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let detail = object?["detail"] as? String ?? ""
        guard let code = object?["code"] as? String, !code.isEmpty else { return .http(http.statusCode, detail) }
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
            .flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }.map { max(0, $0) }
        return .api(status: http.statusCode, code: code, detail: detail, retryAfter: retryAfter)
    }

    /// A 2xx reply that is not the promised shape is the relay's fault, not a decoding detail to show.
    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard let value = try? Wire.decoder.decode(type, from: data) else { throw RelayError.badResponse }
        return value
    }

    private static func path(_ id: UUID) -> String {
        id.uuidString.lowercased()
    }

    /// The relay refuses a longer value with a 422, which would stop every ask: cut it instead.
    private static func clipped(_ text: String, to limit: Int) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit)))
    }

    private static func trimmed(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Relay and session

    /// Round-trip time in milliseconds, and who answered. No token needed.
    func health() async throws -> (health: Health, ms: Int) {
        let start = ContinuousClock.now
        var request = URLRequest(url: baseURL.appending(path: "healthz"))
        request.timeoutInterval = 4
        let data = try await send(request)
        let elapsed = ContinuousClock.now - start
        return (try Self.decode(Health.self, from: data), Int(elapsed / .milliseconds(1)))
    }

    /// Keeps phone → relay and relay → provider connections open. Failures don't matter.
    func warm() async {
        _ = try? await send(request("POST", "v1/warm"))
    }

    /// `subject` goes into the model's prompt for every ask of the session. Sent only when not empty.
    func createSession(deviceLabel: String, subject: String?, locale: String) async throws -> SessionInfo {
        let label = Self.clipped(Self.trimmed(deviceLabel), to: 100)
        return try await send("POST", "v1/sessions", [
            "device_label": label.isEmpty ? "iPhone" : label,
            "subject": Self.optional(Self.clipped(Self.trimmed(subject), to: 200)),
            "locale": Self.optional(Self.clipped(locale, to: 20)),
        ])
    }

    func endSession(_ sessionID: UUID) async {
        _ = try? await send(request("POST", "v1/sessions/\(Self.path(sessionID))/end"))
    }

    // MARK: The ask

    /// One ask as a stream of events. Network errors are retried with the same key, so the relay
    /// joins the running ask or replays the stored one: never a second model call.
    /// `note` replaces the model's user text ("Answer the question(s) in the photo."): see `AskNote`.
    func ask(sessionID: UUID, jpegs: [Data], deadline: Int, key: UUID, prepMs: Int, note: String? = nil,
             retryDelays: [Duration] = [.milliseconds(400), .milliseconds(1500)]) -> AsyncThrowingStream<AskEvent, Error> {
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
                        var finished = false
                        for try await line in lines {
                            guard let (name, data) = parser.feed(line),
                                  let event = AskEvent.decode(name: name, data: data) else { continue }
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

    /// The asks of one session, oldest first, with their reviews.
    func sessionDetail(_ sessionID: UUID) async throws -> SessionDetail {
        try Self.decode(SessionDetail.self, from: try await send(request("GET", "v1/sessions/\(Self.path(sessionID))")))
    }

    /// This user's sessions, newest first.
    func sessions() async throws -> [SessionSummary] {
        try Self.decode([SessionSummary].self, from: try await send(request("GET", "v1/sessions")))
    }

    /// Past questions nearest in meaning to `query`. An empty query asks nothing and finds nothing.
    func search(_ query: String, limit: Int = 5) async throws -> [SearchHit] {
        let text = Self.clipped(Self.trimmed(query), to: 500)
        var request = request("GET", "v1/search")
        let fields = formEncoded([("q", text), ("k", String(min(max(limit, 1), 50)))])
        guard !text.isEmpty, let path = request.url?.absoluteString, let url = URL(string: path + "?" + fields) else { return [] }
        request.url = url
        return try Self.decode([SearchHit].self, from: try await send(request))
    }

    /// The photo a question was read from (JPEG bytes).
    /// ponytail: the first page of its ask only — the route has no page parameter. A question read
    /// from page 2 shows page 1; the upgrade is `?page=N` on the relay and a page count in the ask.
    func questionImage(_ questionID: UUID) async throws -> Data {
        try await send(request("GET", "v1/questions/\(Self.path(questionID))/image"))
    }

    // MARK: Signing in (no token yet)

    func authConfig() async throws -> AuthConfig {
        try Self.decode(AuthConfig.self, from: try await send(request("GET", "v1/auth/config", signedIn: false)))
    }

    /// The nonce an Apple or Google sign-in is bound to: the provider gets `SignInSupport.nonceHash`
    /// of it, the relay gets the nonce itself back with the ID token.
    func authChallenge() async throws -> AuthChallenge {
        try await send("POST", "v1/auth/challenge", [:], signedIn: false)
    }

    func signIn(email: String, password: String) async throws -> AuthResult {
        try await send("POST", "v1/auth/email/login", ["email": email, "password": password], signedIn: false)
    }

    func signUp(name: String, email: String, password: String, inviteCode: String) async throws -> AuthResult {
        try await send("POST", "v1/auth/email/signup",
                       ["name": name, "email": email, "password": password, "invite_code": inviteCode], signedIn: false)
    }

    /// `code` is the reset code printed on the Mac (`app.account reset <email>`).
    func resetPassword(email: String, code: String, newPassword: String) async throws -> AuthResult {
        try await send("POST", "v1/auth/email/reset", ["email": email, "code": code, "password": newPassword], signedIn: false)
    }

    /// `name` is what Apple hands over on the first sign-in only; `inviteCode` is needed to create an account.
    func signInWithApple(identityToken: String, nonce: String, name: String? = nil, inviteCode: String? = nil) async throws -> AuthResult {
        try await send("POST", "v1/auth/apple", ["identity_token": identityToken, "nonce": nonce, "name": Self.optional(name),
                                                 "invite_code": Self.optional(inviteCode)], signedIn: false)
    }

    func signInWithGoogle(idToken: String, nonce: String, inviteCode: String? = nil) async throws -> AuthResult {
        try await send("POST", "v1/auth/google", ["id_token": idToken, "nonce": nonce, "invite_code": Self.optional(inviteCode)],
                       signedIn: false)
    }

    /// A one-time app code for a token: with the PKCE `verifier` after the web sign-in sheet,
    /// without one for the code of a QR.
    func exchange(code: String, verifier: String? = nil) async throws -> AuthResult {
        try await send("POST", "v1/auth/exchange", ["code": code, "verifier": Self.optional(verifier)], signedIn: false)
    }

    // MARK: The account (token)

    func me() async throws -> Account {
        try Self.decode(Account.self, from: try await send(request("GET", "v1/me")))
    }

    func rename(to name: String) async throws -> Account {
        try await send("PATCH", "v1/me", ["name": name])
    }

    /// The reply carries a new token: the old one, on every device and in the web page, is dead.
    func changePassword(current: String, new: String) async throws -> AuthResult {
        try await send("POST", "v1/me/password", ["current_password": current, "new_password": new])
    }

    /// A new token for this device, and the end of every other one.
    func rotateToken() async throws -> AuthResult {
        try await send("POST", "v1/me/tokens/rotate", [:])
    }

    /// The relay asks for the current password when the account has one (`Account.hasPassword`).
    func deleteAccount(currentPassword: String? = nil) async throws {
        _ = try await send(request("POST", "v1/me/delete", json: try Self.json(["current_password": Self.optional(currentPassword)])))
    }

    /// With a PKCE `challenge`: a 60 s code for the web sign-in sheet. Without: a 120 s code, with
    /// the link and QR that sign another device (or the relay's page) in.
    func appCode(challenge: String? = nil) async throws -> AppCode {
        try await send("POST", "v1/me/app-code", ["challenge": Self.optional(challenge)])
    }
}
