//  RelayCore.swift — Relay mode's routes: those marked "both" in docs/BUILD_PLAN.md §6.2, with the same contract as
//  the Mac relay and a local history instead of Postgres and S3.

import Foundation

/// One finished ask, as kept on this device.
struct StoredAsk: Codable, Sendable {
    var clientId: UUID  // the phone's Idempotency-Key
    var sessionId: UUID
    var result: AskResult  // with its questions
    var createdAt: Date
}

/// A flag two tasks share: "the answer has been sent".
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    /// Raises the flag. Nothing lowers it again.
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    /// Whether `set()` was called.
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The relay of Relay mode: its routes, the asks still running, the history kept on this device.
///
/// An actor, so that two requests never change the sessions or the running asks at once. While a model call is awaited
/// it serves the others.
actor RelayCore {
    static let maxImages = 4
    static let maxImageBytes = 8_000_000

    let token: String
    let name: String
    let kind: String
    private var settings: LLMSettings
    private var apiKey: String
    private var sessions: Set<UUID> = []
    private var ended: Set<UUID> = []
    private var asks: [StoredAsk] = []
    private var running: [UUID: Task<StoredAsk, Never>] = [:]
    private let log: @Sendable (String) -> Void
    private let folder: URL

    /// Prepares the relay and reads the history of earlier runs, whose sessions stay valid.
    ///
    /// - Parameters:
    ///   - token: `String`, the one token of this relay, for every phone.
    ///   - name: `String`, how phones list it.
    ///   - kind: `String`, "ipad" or "iphone".
    ///   - settings: `LLMSettings`.
    ///   - apiKey: `String`, of the provider.
    ///   - folder: `URL`, where the history and the photos are kept. A test has one of its own.
    ///   - log: `@escaping @Sendable (String) -> Void`, gets one line for each ask that has ended.
    init(
        token: String, name: String, kind: String, settings: LLMSettings, apiKey: String,
        folder: URL = URL.applicationSupportDirectory.appending(path: "relay", directoryHint: .isDirectory),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.token = token
        self.name = name
        self.kind = kind
        self.settings = settings
        self.apiKey = apiKey
        self.log = log
        self.folder = folder
        try? FileManager.default.createDirectory(
            at: folder.appending(path: "photos"), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: folder.appending(path: "history.json")),
            let stored = try? Wire.decoder.decode([StoredAsk].self, from: data)
        {
            asks = stored
            sessions = Set(stored.map(\.sessionId))
        }
    }

    /// Takes new model settings, for the asks to come. An ask already running keeps those it started with.
    ///
    /// - Parameters:
    ///   - settings: `LLMSettings`.
    ///   - apiKey: `String`.
    func update(settings: LLMSettings, apiKey: String) {
        self.settings = settings
        self.apiKey = apiKey
    }

    // MARK: Routing

    /// Finds the route of a request and answers it. Returns once the last of the response is on its way.
    ///
    /// - Parameters:
    ///   - request: `HTTPRequest`.
    ///   - responder: `HTTPResponder`, the way back to the phone.
    func handle(_ request: HTTPRequest, _ responder: HTTPResponder) async {
        let path = request.path.split(separator: "/").map(String.init)
        if request.method == "GET", path == ["healthz"] {
            responder.send(status: 200, json: Self.json(Health(ok: true, name: name, kind: kind)))
            return
        }
        guard authorized(request) else {  // fails closed: every other route needs the token
            responder.send(status: 401, detail: "missing or invalid token")
            return
        }
        switch (request.method, path.count) {
        case ("POST", 2) where path == ["v1", "warm"]:
            responder.send(status: 204)
        case ("POST", 2) where path == ["v1", "sessions"]:
            createSession(responder)
        case ("GET", 3) where path[0] == "v1" && path[1] == "sessions":
            history(path[2], responder)
        case ("POST", 4) where path[0] == "v1" && path[1] == "sessions" && path[3] == "asks":
            await ask(request, sessionText: path[2], responder)
        case ("POST", 4) where path[0] == "v1" && path[1] == "sessions" && path[3] == "end":
            end(path[2], responder)
        default:
            responder.send(status: 404, detail: "this relay has no such route")
        }
    }

    /// Compares the request's bearer token with the relay's.
    ///
    /// - Parameter request: `HTTPRequest`.
    /// - Returns: `Bool`, false also when there is no token.
    private func authorized(_ request: HTTPRequest) -> Bool {
        guard let header = request.headers["authorization"], header.lowercased().hasPrefix("bearer ") else {
            return false
        }
        let given = Array(header.dropFirst(7).trimmingCharacters(in: .whitespaces).utf8)
        let expected = Array(token.utf8)
        guard given.count == expected.count else { return false }
        return zip(given, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0  // constant time
    }

    /// Opens a session and tells the phone which deadlines it can choose and which model answers each.
    ///
    /// Only memory holds it until its first ask is stored.
    ///
    /// - Parameter responder: `HTTPResponder`.
    private func createSession(_ responder: HTTPResponder) {
        let id = UUID()
        sessions.insert(id)
        let profiles = Dictionary(
            uniqueKeysWithValues: TimeLimit.offered.map {
                (String($0), DeadlineProfile.resolve(deadline: $0, settings: settings).text)
            })
        let info = SessionInfo(
            sessionId: id, provider: settings.provider, deadlines: TimeLimit.offered,
            defaultDeadlineS: Double(TimeLimit.usual), profiles: profiles)
        responder.send(status: 201, json: Self.json(info))
    }

    /// Sends what a session has asked so far, in the order the asks ended, with the reviews. One still running is not
    /// in it, or, when it is tried again, as it failed before.
    ///
    /// - Parameters:
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `HTTPResponder`.
    private func history(_ sessionText: String, _ responder: HTTPResponder) {
        guard let session = UUID(uuidString: sessionText), sessions.contains(session) else {
            responder.send(status: 404, detail: "unknown session")
            return
        }
        /// What this relay knows of a session: its id.
        struct SessionRef: Encodable { let id: UUID }
        /// The reply, in the shape of the Mac relay's.
        struct Body: Encodable {
            let session: SessionRef
            let asks: [AskResult]
        }
        let results = asks.filter { $0.sessionId == session }.map(\.result)
        responder.send(status: 200, json: Self.json(Body(session: SessionRef(id: session), asks: results)))
    }

    /// Ends a session, which then takes no more asks, and sends its numbers.
    ///
    /// Only memory holds that it ended: after a restart of Relay mode, a session known by its stored asks takes new
    /// ones.
    ///
    /// - Parameters:
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `HTTPResponder`.
    private func end(_ sessionText: String, _ responder: HTTPResponder) {
        guard let session = UUID(uuidString: sessionText), sessions.contains(session) else {
            responder.send(status: 404, detail: "unknown session")
            return
        }
        ended.insert(session)
        let mine = asks.filter { $0.sessionId == session }
        /// The session in three numbers. The Mac relay's summary has the median time and the cost too.
        struct Summary: Encodable {
            let asks: Int
            let questions: Int
            let insideDeadline: Int
        }
        let summary = Summary(
            asks: mine.count, questions: mine.reduce(0) { $0 + ($1.result.questions?.count ?? 0) },
            insideDeadline: mine.filter { $0.result.status == "answered" }.count)
        responder.send(status: 200, json: Self.json(summary))
    }

    // MARK: The ask

    /// Checks an ask, runs it, then stores it. Its events go to the phone while it runs.
    ///
    /// One key, one ask: an answer or a refusal is replayed, and a phone that sends a running ask again gets its events
    /// all at once, when that ask has ended. An ask that failed is not settled: it runs again under its id.
    ///
    /// - Parameters:
    ///   - request: `HTTPRequest`, a form with `deadline_s` (see `TimeLimit`), the JPEGs under `images` and, when there
    ///     is something to add for the model, `note`.
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `HTTPResponder`.
    private func ask(_ request: HTTPRequest, sessionText: String, _ responder: HTTPResponder) async {
        guard let key = request.headers["idempotency-key"].flatMap(UUID.init(uuidString:)) else {
            responder.send(status: 422, detail: "Idempotency-Key must be a UUID")
            return
        }
        let form = HTTPParser.multipart(body: request.body, contentType: request.headers["content-type"] ?? "")
        guard let limit = TimeLimit(field: form.fields["deadline_s"], start: request.arrived) else {
            responder.send(status: 422, detail: "deadline_s must be one of \(TimeLimit.offered)")
            return
        }
        let images = form.files.filter { $0.name == "images" }.map(\.data)
        guard (1...Self.maxImages).contains(images.count) else {
            responder.send(status: 422, detail: "send 1 to \(Self.maxImages) images")
            return
        }
        guard images.allSatisfy({ $0.count <= Self.maxImageBytes }) else {
            responder.send(status: 413, detail: "image too large")
            return
        }
        guard images.allSatisfy({ $0.starts(with: [0xFF, 0xD8, 0xFF]) }) else {
            responder.send(status: 415, detail: "images must be JPEG")
            return
        }
        // Idempotency: a settled ask is replayed, a running one is joined. Never two model calls at once for one key.
        let earlier = asks.first { $0.clientId == key }
        if let earlier, earlier.result.status != "failed" {
            Self.replay(earlier, responder)
            return
        }
        if let task = running[key] {
            Self.replay(await task.value, responder)
            return
        }
        guard let session = UUID(uuidString: sessionText), sessions.contains(session) else {
            responder.send(status: 404, detail: "unknown session")
            return
        }
        guard !ended.contains(session) else {
            responder.send(status: 409, detail: "this session has ended")
            return
        }
        let client = LLMClient(settings: settings, apiKey: apiKey)
        let askID = earlier?.result.askId ?? UUID()
        let task = Task {
            let result = await Self.run(
                client: client, images: images, note: form.fields["note"], limit: limit, askID: askID,
                responder: responder)
            let stored = StoredAsk(clientId: key, sessionId: session, result: result, createdAt: Date())
            // Before anyone hears of the end: a phone that asks again the moment it reads `done` must find it here.
            running[key] = nil
            asks.removeAll { $0.clientId == key }
            asks.append(stored)
            return stored
        }
        running[key] = task
        let stored = await task.value  // the actor serves other requests while this one waits
        Self.finish(stored, responder)
        save(stored, images: images)
        let result = stored.result
        // Never the issues: the provider's and the model's own words may repeat the question or the note.
        log(
            "\(result.status) · \(limit.seconds) s · answer in \(result.ttfaMs.map { "\($0) ms" } ?? "–") · \(result.model ?? "")"
        )
    }

    /// Calls the model and sends its events as they come. A phone that disconnects doesn't cancel it.
    ///
    /// At the deadline a phone without an answer gets a `timeout`. The model has `TimeLimit.grace` more, then the call
    /// is cut: an answer in that time still goes out, marked late. `done` is left to the caller, once the ask is stored.
    ///
    /// - Parameters:
    ///   - client: `LLMClient`, with the settings of the moment the ask came in.
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - note: `String?`, for the model, as the phone sent it. Never logged.
    ///   - limit: `TimeLimit`, whose clock the times sent to the phone are read from.
    ///   - askID: `UUID`, a new one, or that of the try that failed before.
    ///   - responder: `HTTPResponder`.
    /// - Returns: `AskResult` with its questions, whatever the outcome.
    private static func run(
        client: LLMClient, images: [Data], note: String?, limit: TimeLimit, askID: UUID, responder: HTTPResponder
    ) async -> AskResult {
        let profile = DeadlineProfile.resolve(deadline: limit.seconds, settings: client.settings)
        responder.startEvents()
        responder.event(
            "accepted", json(AcceptedPayload(askId: askID, deadlineS: Double(limit.seconds), model: profile.model)))
        let overheadMs = limit.elapsedMs

        let answered = Flag()
        let watcher = Task {
            // Without a tolerance the system may wake it late, by half a second in ten.
            try? await Task.sleep(until: limit.deadline, tolerance: .zero, clock: .continuous)
            if !Task.isCancelled, !answered.isSet { responder.event("timeout", json(["deadline_s": limit.seconds])) }
        }
        let work = Task { () -> (ttfaMs: Int?, final: LLMFinal) in
            var ttfaMs: Int?
            var final = LLMFinal(
                status: "error", model: profile.model, error: "the model stream ended without a result")
            do {
                for try await event in client.stream(images: images, deadline: limit.seconds, note: note) {
                    switch event {
                    case .answers(let answers) where ttfaMs == nil && !answers.isEmpty:
                        let elapsed = limit.elapsedMs
                        ttfaMs = elapsed
                        answered.set()
                        responder.event(
                            "answer",
                            json(AnswerPayload(answers: answers, ttfaMs: elapsed, late: limit.isLate(elapsed))))
                    case .final(let value):
                        final = value
                    default:
                        break
                    }
                }
                // A call that was cut ends here too, without an error: with no result, or with half a reply.
                if final.status == "error" { try Task.checkCancellation() }
            } catch {
                final =
                    Task.isCancelled
                    ? LLMFinal(
                        status: "timeout", model: profile.model,
                        error: "no reply within \(limit.seconds + TimeLimit.grace) s")
                    : LLMFinal(status: "error", model: profile.model, error: error.localizedDescription)
            }
            return (ttfaMs, final)
        }
        let cap = Task {  // the hard limit: deadline + grace
            try? await Task.sleep(until: limit.end, tolerance: .zero, clock: .continuous)
            if !Task.isCancelled { work.cancel() }
        }
        var (ttfaMs, final) = await work.value
        watcher.cancel()
        cap.cancel()
        let totalMs = limit.elapsedMs

        var status = "failed"
        var issues = final.issues
        let questions = final.status == "ok" ? final.questions : []
        if final.status == "refused" {
            status = "refused"
            issues = [final.error ?? "refused"]
        } else if final.status != "ok" {
            issues = [final.error ?? final.status]
        } else if questions.isEmpty {
            issues = issues.isEmpty ? ["no legible question in the photo"] : issues
        } else {
            if ttfaMs == nil {  // the scanner missed the answers: send them now
                ttfaMs = totalMs
                let answers = questions.map {
                    QuickAnswer(index: $0.index, answer: $0.answer, confidence: $0.confidence)
                }
                responder.event(
                    "answer", json(AnswerPayload(answers: answers, ttfaMs: totalMs, late: limit.isLate(totalMs))))
            }
            status = limit.isLate(ttfaMs ?? totalMs) ? "late" : "answered"
            responder.event("review", json(ReviewPayload(questions: questions, issues: issues)))
        }
        return AskResult(
            askId: askID, status: status, deadlineS: Double(limit.seconds), ttfaMs: ttfaMs, totalMs: totalMs,
            overheadMs: overheadMs, model: final.model, issues: issues, questions: questions)
    }

    /// Sends the last event of an ask, `done`, which has no questions in it, and ends the stream.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`.
    ///   - responder: `HTTPResponder`.
    private static func finish(_ stored: StoredAsk, _ responder: HTTPResponder) {
        var result = stored.result
        result.questions = nil
        responder.event("done", json(result))
        responder.finish()
    }

    /// Sends a finished ask again, as the same events. No model call.
    ///
    /// Two things are not stored, so not sent again: a `timeout`, and an answer whose call then failed.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`.
    ///   - responder: `HTTPResponder`.
    private static func replay(_ stored: StoredAsk, _ responder: HTTPResponder) {
        let result = stored.result
        let questions = result.questions ?? []
        responder.startEvents()
        if let askID = result.askId {
            responder.event(
                "accepted",
                json(
                    AcceptedPayload(
                        askId: askID, deadlineS: result.deadlineS ?? Double(TimeLimit.usual), model: result.model)))
        }
        if !questions.isEmpty {
            let answers = questions.map { QuickAnswer(index: $0.index, answer: $0.answer, confidence: $0.confidence) }
            responder.event(
                "answer", json(AnswerPayload(answers: answers, ttfaMs: result.ttfaMs, late: result.status == "late")))
            responder.event("review", json(ReviewPayload(questions: questions, issues: result.issues)))
        }
        finish(stored, responder)
    }

    // MARK: Local history

    /// Writes the history and the photos of an ask to this device. A write that fails is ignored: the phone has its
    /// answer.
    ///
    /// The photos stay when their ask leaves the history.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`, already in `asks`.
    ///   - images: `[Data]`, its JPEGs.
    private func save(_ stored: StoredAsk, images: [Data]) {
        // ponytail: rewrites the whole history file per ask and keeps the last 500. Fine for a classroom;
        // move to SQLite (or sync to the Mac relay) if an iPad must hold months of questions.
        if asks.count > 500 { asks.removeFirst(asks.count - 500) }
        try? Wire.encoder.encode(asks).write(to: folder.appending(path: "history.json"), options: .atomic)
        guard let askID = stored.result.askId else { return }
        for (index, jpeg) in images.enumerated() {
            try? jpeg.write(to: folder.appending(path: "photos/\(askID.uuidString)-\(index + 1).jpg"))
        }
    }

    /// Encodes a value as the contract writes it, in snake_case.
    ///
    /// - Parameter value: `T`.
    /// - Returns: `Data`, `{}` when it cannot be encoded.
    private static func json<T: Encodable>(_ value: T) -> Data {
        (try? Wire.encoder.encode(value)) ?? Data("{}".utf8)
    }
}
