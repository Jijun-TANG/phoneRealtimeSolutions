//  RelayCore.swift — the relay inside the app: the routes marked "both" in docs/BUILD_PLAN.md §6.2, with the same
//  contract as the Mac relay and a local history instead of Postgres and S3. Relay mode serves them to other phones
//  (HTTPServer), direct mode to this app alone (DirectTransport).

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
    ///
    /// The task in `RelayCore.run` that reads the model calls this, just before the `answer` event goes out. The
    /// watcher of the time limit may be looking at `isSet` at the very same moment, from another thread. The lock is
    /// there for that.
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    /// Whether `set()` was called.
    ///
    /// The watcher in `RelayCore.run` reads it once, when the time limit has passed. If no answer has gone out by then,
    /// the phone gets a `timeout` event and goes on waiting for the late answer.
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The relay of Relay mode and of direct mode: its routes, the asks still running, the history.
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
    private let folder: URL?
    /// When the provider last heard of a warm-up. nil when it has not since the settings changed.
    private var warmedAt: ContinuousClock.Instant?

    /// Prepares the relay and reads the history of earlier runs, whose sessions stay valid.
    ///
    /// `RelayHost.start` makes it before the server, so the history is in memory before the first request can come. The
    /// file it reads was written by `save` in an earlier run. A phone can go on in a session in which it has asked
    /// something, and for any other it gets a 404 and opens a new one by itself. The Rust relay has `load_memory` for
    /// this, which reads the asks and the sessions out of the database. `DirectTransport.init` makes the one of direct
    /// mode without a folder, so that one reads nothing and starts empty at each launch of the app. In
    /// `RelayServerTests` a second relay on the same folder plays a restart.
    ///
    /// - Parameters:
    ///   - token: `String`, the one token of this relay, for every phone.
    ///   - name: `String`, how phones list it.
    ///   - kind: `String`, "ipad", "iphone", or "direct" for the one that answers this app alone.
    ///   - settings: `LLMSettings`.
    ///   - apiKey: `String`, of the provider.
    ///   - folder: `URL?`, where the history and the photos are kept, nil to keep them nowhere: the asks then live as
    ///     long as this relay. A test has one of its own.
    ///   - log: `@escaping @Sendable (String) -> Void`, gets one line for each ask that has ended.
    init(
        token: String, name: String, kind: String, settings: LLMSettings, apiKey: String,
        folder: URL? = URL.applicationSupportDirectory.appending(path: "relay", directoryHint: .isDirectory),
        log: @escaping @Sendable (String) -> Void
    ) {
        self.token = token
        self.name = name
        self.kind = kind
        self.settings = settings
        self.apiKey = apiKey
        self.log = log
        self.folder = folder
        guard let folder else { return }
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
    /// Called by `RelayHost.applySettings` after a change on the screen of Relay mode, and by `DirectTransport` before
    /// every request, changed or not. Another provider or key has no open connection yet: the next `warm` opens one.
    ///
    /// When something has changed on the screen of Relay mode, `RelayHost.applySettings` calls this in a task. The core
    /// is an actor, which does one thing at a time, so the change waits for its turn and never lands in the middle of a
    /// step. Each `ask` hands a copy of the settings to its `LLMClient`, and that copy is what a running ask keeps. On
    /// the Mac the same change needs another `.env` and a restart.
    ///
    /// - Parameters:
    ///   - settings: `LLMSettings`.
    ///   - apiKey: `String`.
    func update(settings: LLMSettings, apiKey: String) {
        if settings != self.settings || apiKey != self.apiKey { warmedAt = nil }
        self.settings = settings
        self.apiKey = apiKey
    }

    // MARK: Routing

    /// Finds the route of a request and answers it. Returns once the last of the response is on its way.
    ///
    /// `HTTPServer.read` starts a task for every complete request in Relay mode, and the handler that `RelayHost.start`
    /// has set brings it here. In direct mode `DirectTransport.answer` calls it in a task of its own, with a
    /// `DirectResponder` as the way back. Either way the requests come from `RelayClient` on the phone. Only the health
    /// check is open to everyone, and for all the rest `authorized` is asked first. Requests take turns on the actor,
    /// but a turn can also end at an `await`: while one ask waits for its model, the next request is served already.
    /// The warm-up gets its 204 first, and only then does `warm` refresh the connection to the provider, at most once
    /// in 20 seconds, as the Mac relays do. The list of sessions is a route of the Mac only, and from the 404 the app
    /// learns that it has to ask for the current session instead.
    ///
    /// - Parameters:
    ///   - request: `HTTPRequest`.
    ///   - responder: `any Responder`, the way back to the phone.
    func handle(_ request: HTTPRequest, _ responder: any Responder) async {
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
            responder.send(status: 204, json: Data())
            await warm()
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

    /// Keeps the connection to the provider open, so that the next ask doesn't pay for a TLS handshake.
    ///
    /// Called by `handle` for `POST /v1/warm`, after the reply: nobody waits for it. The app sends one every 25 s while
    /// its camera is on screen, and Relay mode hears as many as it has phones, so the provider gets one in 20 s, as from
    /// the Mac relays. The actor serves asks while `LLMClient.warm` waits for the provider.
    private func warm() async {
        if let warmedAt, ContinuousClock.now - warmedAt < .seconds(20) { return }
        warmedAt = .now
        await LLMClient(settings: settings, apiKey: apiKey).warm()
    }

    /// Compares the request's bearer token with the relay's.
    ///
    /// `handle` asks this before every route but the health check, when it has looked at nothing but the method and the
    /// path. `RelayHost.init` has made the token, and every phone got the same one from the QR code of
    /// `RelayHost.pairingLink`. After a refusal the app asks once more with `GET /v1/me`, is refused again, and shows
    /// the sign-in screen for this relay. On the Mac `current_user` is in this place and tells the users apart.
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
    /// The phone asks for this through `AppModel.ensureSession`, when the Answer tab opens or at the latest with the
    /// first question. What the phone says about itself and about the subject is not read. What it is told in return
    /// shows up in two places of the app: the time limits under Settings, and the model of each under LLM settings. On
    /// the Mac a session is also a row in the database.
    ///
    /// - Parameter responder: `any Responder`.
    private func createSession(_ responder: any Responder) {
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
    /// This answers the History tab of a phone whose relay is an iPad, and that of this device in direct mode.
    /// `AppModel.loadCurrentSession` asks for the one session in progress, because this relay has no list of sessions.
    /// The asks come from memory, where the task in `ask` puts each one when it has ended. There are no photos to be
    /// had here: the route for them exists on the Mac only.
    ///
    /// - Parameters:
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `any Responder`.
    private func history(_ sessionText: String, _ responder: any Responder) {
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
    /// When the user starts a new session or signs out, the phone comes here through `RelayClient.endSession`, and does
    /// not read the reply. From then on `ask` finds the session among the ended ones and answers a new question with a
    /// 409. One that was answered before can still be replayed, because `ask` looks at the key first.
    ///
    /// - Parameters:
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `any Responder`.
    private func end(_ sessionText: String, _ responder: any Responder) {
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
    /// Every ask of a phone arrives here from `handle`, once the token was checked: the form is read with
    /// `HTTPParser.multipart` and the time limit with `TimeLimit`, then the key, the same for every try of one ask,
    /// decides between `replay` and `run`. Between the look at the keys and the new entry in `running` there is no
    /// `await`, so two requests with one key can never both start a model call. The run has a task of its own, which
    /// goes on when the phone hangs up, and meanwhile the actor serves other phones. At the end the result is in memory
    /// first, then `finish` tells the phone, and only then does `save` write to the disk, which it skips in direct
    /// mode, and the log get its line. On the Mac `create_ask` and `run_ask` share this work.
    ///
    /// - Parameters:
    ///   - request: `HTTPRequest`, a form with `deadline_s` (see `TimeLimit`), the JPEGs under `images` and, when there
    ///     is something to add for the model, `note`.
    ///   - sessionText: `String`, the id as the path has it.
    ///   - responder: `any Responder`.
    private func ask(_ request: HTTPRequest, sessionText: String, _ responder: any Responder) async {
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
    /// `ask` starts this in a task, and it is not bound to the actor, so the questions of several phones run side by
    /// side. After `accepted` three tasks work at the same time: one reads `LLMClient.stream` and sends the `answer`
    /// event, one sleeps until `TimeLimit.deadline` and looks whether that has happened, and one sleeps until
    /// `TimeLimit.end` and cancels the first. When the first has ended, the two others are cancelled, the `review`
    /// event goes out, and `ask` keeps the result, where `run_ask` on the Mac writes it to the database. When the iPad
    /// app leaves the screen, iPadOS suspends it, and every ask stands still with it.
    ///
    /// - Parameters:
    ///   - client: `LLMClient`, with the settings of the moment the ask came in.
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - note: `String?`, for the model, as the phone sent it. Never logged.
    ///   - limit: `TimeLimit`, whose clock the times sent to the phone are read from.
    ///   - askID: `UUID`, a new one, or that of the try that failed before.
    ///   - responder: `any Responder`.
    /// - Returns: `AskResult` with its questions, whatever the outcome.
    private static func run(
        client: LLMClient, images: [Data], note: String?, limit: TimeLimit, askID: UUID, responder: any Responder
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
    /// `ask` calls this once the result is in memory, and `replay` at the end of its events. On the phone
    /// `AskItem.apply` takes it as the end of the ask, good or bad. This relay says nothing about stored photos, so
    /// after an answer the phone lets go of its own copies. `RelayClient.ask` waits for exactly this event: a
    /// connection that ends without it counts as lost, and the same ask is sent again.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`.
    ///   - responder: `any Responder`.
    private static func finish(_ stored: StoredAsk, _ responder: any Responder) {
        var result = stored.result
        result.questions = nil
        responder.event("done", json(result))
        responder.finish()
    }

    /// Sends a finished ask again, as the same events. No model call.
    ///
    /// Two things are not stored, so not sent again: a `timeout`, and an answer whose call then failed.
    ///
    /// This is for a key that `ask` knows already: the question was answered or refused before, or it was still running
    /// and has just ended. That happens when a phone lost its connection and `RelayClient.ask` sends the same request
    /// again. To the phone the events look like those of a live ask, only that they come all at once. The `replay` of
    /// the Mac relays also stores photos that are still missing in the photo store.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`.
    ///   - responder: `any Responder`.
    private static func replay(_ stored: StoredAsk, _ responder: any Responder) {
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
    /// answer. Without a folder nothing is written, and the history in memory keeps its length.
    ///
    /// Called by `ask` once `done` has gone out, so the phone waits for none of it.
    ///
    /// The photos stay when their ask leaves the history.
    ///
    /// The writing happens on the actor, and another request has to wait until it is over. At the next start of Relay
    /// mode `init` reads `history.json` back, but nothing in the app reads the photos again. The core that
    /// `DirectTransport` makes for direct mode has no folder, so there it only trims the list in memory. On the Mac
    /// PostgreSQL and the photo store do this job.
    ///
    /// - Parameters:
    ///   - stored: `StoredAsk`, already in `asks`.
    ///   - images: `[Data]`, its JPEGs.
    private func save(_ stored: StoredAsk, images: [Data]) {
        // ponytail: rewrites the whole history file per ask and keeps the last 500. Fine for a classroom;
        // move to SQLite (or sync to the Mac relay) if an iPad must hold months of questions.
        if asks.count > 500 { asks.removeFirst(asks.count - 500) }
        guard let folder else { return }
        try? Wire.encoder.encode(asks).write(to: folder.appending(path: "history.json"), options: .atomic)
        guard let askID = stored.result.askId else { return }
        for (index, jpeg) in images.enumerated() {
            try? jpeg.write(to: folder.appending(path: "photos/\(askID.uuidString)-\(index + 1).jpg"))
        }
    }

    /// Encodes a value as the contract writes it, in snake_case.
    ///
    /// Every event and every reply that is not a refusal is written here, just before `HTTPResponder` sends it. The
    /// encoder stands in `Wire` beside the decoder the phone reads with, so both sides spell a field alike. The short
    /// routes call this on the actor, the tasks of `run` outside of it and perhaps at the same moment.
    ///
    /// - Parameter value: `T`.
    /// - Returns: `Data`, `{}` when it cannot be encoded.
    private static func json<T: Encodable>(_ value: T) -> Data {
        (try? Wire.encoder.encode(value)) ?? Data("{}".utf8)
    }
}
