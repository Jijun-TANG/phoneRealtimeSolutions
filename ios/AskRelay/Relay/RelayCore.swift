//  RelayCore.swift — Relay mode's routes: the same contract as the Mac relay (docs/BUILD_PLAN.md §6),
//  with a local history instead of Postgres and S3.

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

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

actor RelayCore {
    static let deadlines = [5, 10, 30, 60]
    static let graceSeconds = 30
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

    init(token: String, name: String, kind: String, settings: LLMSettings, apiKey: String,
         log: @escaping @Sendable (String) -> Void) {
        self.token = token
        self.name = name
        self.kind = kind
        self.settings = settings
        self.apiKey = apiKey
        self.log = log
        folder = URL.applicationSupportDirectory.appending(path: "relay", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder.appending(path: "photos"), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: folder.appending(path: "history.json")),
           let stored = try? Wire.decoder.decode([StoredAsk].self, from: data) {
            asks = stored
            sessions = Set(stored.map(\.sessionId))
        }
    }

    func update(settings: LLMSettings, apiKey: String) {
        self.settings = settings
        self.apiKey = apiKey
    }

    // MARK: Routing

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

    private func authorized(_ request: HTTPRequest) -> Bool {
        guard let header = request.headers["authorization"], header.lowercased().hasPrefix("bearer ") else { return false }
        let given = Array(header.dropFirst(7).trimmingCharacters(in: .whitespaces).utf8), expected = Array(token.utf8)
        guard given.count == expected.count else { return false }
        return zip(given, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0  // constant time
    }

    private func createSession(_ responder: HTTPResponder) {
        let id = UUID()
        sessions.insert(id)
        let profiles = Dictionary(uniqueKeysWithValues: Self.deadlines.map {
            (String($0), DeadlineProfile.resolve(deadline: $0, settings: settings).text)
        })
        let info = SessionInfo(sessionId: id, provider: settings.provider, deadlines: Self.deadlines,
                               defaultDeadlineS: 10, profiles: profiles)
        responder.send(status: 201, json: Self.json(info))
    }

    private func history(_ sessionText: String, _ responder: HTTPResponder) {
        guard let session = UUID(uuidString: sessionText), sessions.contains(session) else {
            responder.send(status: 404, detail: "unknown session")
            return
        }
        struct SessionRef: Encodable { let id: UUID }
        struct Body: Encodable { let session: SessionRef; let asks: [AskResult] }
        let results = asks.filter { $0.sessionId == session }.map(\.result)
        responder.send(status: 200, json: Self.json(Body(session: SessionRef(id: session), asks: results)))
    }

    private func end(_ sessionText: String, _ responder: HTTPResponder) {
        guard let session = UUID(uuidString: sessionText), sessions.contains(session) else {
            responder.send(status: 404, detail: "unknown session")
            return
        }
        ended.insert(session)
        let mine = asks.filter { $0.sessionId == session }
        struct Summary: Encodable { let asks: Int; let questions: Int; let insideDeadline: Int }
        let summary = Summary(asks: mine.count, questions: mine.reduce(0) { $0 + ($1.result.questions?.count ?? 0) },
                              insideDeadline: mine.filter { $0.result.status == "answered" }.count)
        responder.send(status: 200, json: Self.json(summary))
    }

    // MARK: The ask

    private func ask(_ request: HTTPRequest, sessionText: String, _ responder: HTTPResponder) async {
        let started = ContinuousClock.now
        guard let key = request.headers["idempotency-key"].flatMap(UUID.init(uuidString:)) else {
            responder.send(status: 422, detail: "Idempotency-Key must be a UUID")
            return
        }
        let form = HTTPParser.multipart(body: request.body, contentType: request.headers["content-type"] ?? "")
        let deadline = Int(Double(form.fields["deadline_s"] ?? "10") ?? 0)
        guard Self.deadlines.contains(deadline) else {
            responder.send(status: 422, detail: "deadline_s must be one of \(Self.deadlines)")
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
        // Idempotency: a finished ask is replayed, a running one is joined. Never a second model call.
        if let stored = asks.first(where: { $0.clientId == key }) {
            Self.replay(stored, responder)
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
        let task = Task {
            await Self.run(client: client, images: images, deadline: deadline, key: key, session: session,
                           started: started, responder: responder)
        }
        running[key] = task
        let stored = await task.value  // the actor serves other requests while this one waits
        running[key] = nil
        asks.append(stored)
        save(stored, images: images)
        let result = stored.result
        log("\(result.status) · \(deadline) s · answer in \(result.ttfaMs.map { "\($0) ms" } ?? "–") · \(result.model ?? "")"
            + (result.issues.first.map { " · \($0)" } ?? ""))
    }

    /// The model call and its event stream. A phone that disconnects doesn't cancel it.
    private static func run(client: LLMClient, images: [Data], deadline: Int, key: UUID, session: UUID,
                            started: ContinuousClock.Instant, responder: HTTPResponder) async -> StoredAsk {
        let askID = UUID()
        let profile = DeadlineProfile.resolve(deadline: deadline, settings: client.settings)
        responder.startEvents()
        responder.event("accepted", json(AcceptedPayload(askId: askID, deadlineS: Double(deadline), model: profile.model)))
        let overheadMs = ms(since: started)

        let answered = Flag()
        let watcher = Task {
            try? await Task.sleep(for: .seconds(deadline))
            if !Task.isCancelled, !answered.isSet { responder.event("timeout", json(["deadline_s": deadline])) }
        }
        let work = Task { () -> (ttfaMs: Int?, final: LLMFinal) in
            var ttfaMs: Int?
            var final = LLMFinal(status: "error", model: profile.model, error: "the model stream ended without a result")
            do {
                for try await event in client.stream(images: images, deadline: deadline) {
                    switch event {
                    case .answers(let answers) where ttfaMs == nil && !answers.isEmpty:
                        let elapsed = ms(since: started)
                        ttfaMs = elapsed
                        answered.set()
                        responder.event("answer", json(AnswerPayload(answers: answers, ttfaMs: elapsed,
                                                                     late: elapsed > deadline * 1000)))
                    case .final(let value):
                        final = value
                    default:
                        break
                    }
                }
            } catch {
                final = Task.isCancelled
                    ? LLMFinal(status: "timeout", model: profile.model, error: "no reply within \(deadline + graceSeconds) s")
                    : LLMFinal(status: "error", model: profile.model, error: error.localizedDescription)
            }
            return (ttfaMs, final)
        }
        let cap = Task {  // the hard limit: deadline + grace
            try? await Task.sleep(for: .seconds(deadline + graceSeconds))
            if !Task.isCancelled { work.cancel() }
        }
        var (ttfaMs, final) = await work.value
        watcher.cancel()
        cap.cancel()
        let totalMs = ms(since: started)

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
                let answers = questions.map { QuickAnswer(index: $0.index, answer: $0.answer, confidence: $0.confidence) }
                responder.event("answer", json(AnswerPayload(answers: answers, ttfaMs: totalMs, late: totalMs > deadline * 1000)))
            }
            status = (ttfaMs ?? totalMs) > deadline * 1000 ? "late" : "answered"
            responder.event("review", json(ReviewPayload(questions: questions, issues: issues)))
        }
        var result = AskResult(askId: askID, status: status, deadlineS: Double(deadline), ttfaMs: ttfaMs, totalMs: totalMs,
                               overheadMs: overheadMs, model: final.model, issues: issues, questions: nil)
        responder.event("done", json(result))
        responder.finish()
        result.questions = questions
        return StoredAsk(clientId: key, sessionId: session, result: result, createdAt: Date())
    }

    private static func replay(_ stored: StoredAsk, _ responder: HTTPResponder) {
        var result = stored.result
        let questions = result.questions ?? []
        result.questions = nil
        responder.startEvents()
        if let askID = result.askId {
            responder.event("accepted", json(AcceptedPayload(askId: askID, deadlineS: result.deadlineS ?? 10, model: result.model)))
        }
        if !questions.isEmpty {
            let answers = questions.map { QuickAnswer(index: $0.index, answer: $0.answer, confidence: $0.confidence) }
            responder.event("answer", json(AnswerPayload(answers: answers, ttfaMs: result.ttfaMs, late: result.status == "late")))
            responder.event("review", json(ReviewPayload(questions: questions, issues: result.issues)))
        }
        responder.event("done", json(result))
        responder.finish()
    }

    // MARK: Local history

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

    private static func json<T: Encodable>(_ value: T) -> Data {
        (try? Wire.encoder.encode(value)) ?? Data("{}".utf8)
    }

    private static func ms(since instant: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - instant) / .milliseconds(1))
    }
}
