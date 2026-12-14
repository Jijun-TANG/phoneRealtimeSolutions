//  AppModel+Asks.swift — answer mode: the session, the photo on its way to an ask, the ask stream.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension AppModel {
    // MARK: Session

    /// Forgets the session and what belonged to it: its asks, those in line too, photos not sent yet, the history. The
    /// relay is not told.
    func resetSession() {
        sessionID = nil
        asks = []
        asking = nil
        queue = []
        profiles = [:]
        provider = nil
        status = .unknown
        capture.discard()
        historyTask?.cancel()
        searchTask?.cancel()
        history = HistoryState()
    }

    /// Ends the session on the relay and opens a fresh one.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the new session is open.
    @discardableResult
    func newSession() -> Task<Void, Never> {
        if let client, let sessionID { Task { await client.endSession(sessionID) } }
        resetSession()
        return Task { await prepare() }
    }

    /// Gets ready for the first tap, when answer mode appears: checks the relay, opens the session, keeps connections
    /// warm.
    ///
    /// The session exists before the first tap, so the first ask doesn't pay for it. One that could not be opened is no
    /// error here: the first ask tries again. Only a refused token goes on the banner.
    func prepare() async {
        guard client != nil else { return }
        await refreshStatus()
        if status != .offline { _ = try? await authorized { try await self.ensureSession($0) } }
        warmTask?.cancel()
        let interval = timing.warmInterval
        warmTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let client = self?.client else { return }
                await client.warm()
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// Stops the warm-up calls: answer mode is off screen, or the relay is no longer in use.
    func pause() {
        warmTask?.cancel()
    }

    /// Checks the active relay and its round trip, into `status`.
    private func refreshStatus() async {
        guard let client else { return }
        status = (try? await client.health()).map { .online($0.ms) } ?? .offline
    }

    /// Gives the open session, or opens one.
    ///
    /// A new session also says what its relay offers: a time limit it does not have is replaced by its default.
    ///
    /// - Parameter client: `RelayClient`, the active relay.
    /// - Returns: `UUID`, the session's id.
    /// - Throws: `RelayError` or `URLError`, as `createSession` does, `CancellationError` when another relay was chosen
    ///   meanwhile.
    private func ensureSession(_ client: RelayClient) async throws -> UUID {
        if let sessionID { return sessionID }
        let info = try await client.createSession(
            deviceLabel: environment.deviceLabel, subject: settings.subject,
            locale: Locale.current.identifier)
        guard client.baseURL == activeRelay?.baseURL else { throw CancellationError() }
        sessionID = info.sessionId
        profiles = info.profiles
        provider = info.provider
        // The default is looked up, never converted: `Int` of a number too large stops the app. A limit too large to be
        // counted in milliseconds would too.
        deadlines = info.deadlines.filter { (1...3600).contains($0) }
        if !deadlines.contains(settings.deadline) {
            settings.deadline = deadlines.first { Double($0) == info.defaultDeadlineS } ?? deadlines.first ?? 10
        }
        return info.sessionId
    }

    // MARK: LLM settings

    /// Commits the subject draft.
    ///
    /// An unchanged subject does nothing; a new one forgets the session, so the next `prepare()` or ask opens a session
    /// that carries it.
    ///
    /// - Parameter text: `String`, as typed.
    func setSubject(_ text: String) {
        if settings.setSubject(text) { sessionID = nil }
    }

    /// Commits the instruction draft: it is part of the note of the next ask.
    ///
    /// - Parameter text: `String`, as typed.
    func setInstruction(_ text: String) {
        _ = settings.setInstruction(text)
    }

    /// Whether the relay runs its built-in demo model, which answers the same four answers whatever is asked.
    var isDemoModel: Bool {
        provider == "fake"
    }

    /// Whether the subject reaches the model. An iPad or iPhone in Relay mode ignores it: its field is disabled.
    var usesSubject: Bool {
        !["ipad", "iphone"].contains(activeRelay?.kind)
    }

    /// The banner on top of LLM settings, when nothing on that screen can change the answers.
    var llmNote: String? {
        if isDemoModel {
            return
                "This relay runs the built-in demo model. It gives four canned answers in turn (B, Au, C, Molière) whatever the "
                + "photo shows, so nothing on this screen changes them. For real answers set LLM_PROVIDER and a key in .env on the "
                + "Mac and restart both relays (Run and test guide, section 9)."
        }
        return usesSubject ? nil : "This relay does not use the subject."
    }

    // MARK: Taking the photo

    /// "Send to Mac" / "Send to iPad": the label follows the active relay.
    var sendLabel: String {
        switch activeRelay?.kind {
        case "ipad": "Send to iPad"
        case "iphone": "Send to iPhone"
        default: "Send to Mac"
        }
    }

    /// The shutter tap, or a photo picked from the library: may a photo be taken now?
    ///
    /// - Returns: `Bool`, true: take (or load) the photo now, then call `photoTaken(_:)` or `photoFailed(_:)`. False:
    ///   not now (a photo is already on its way, or under review).
    func shutter() -> Bool {
        guard capture.shutter(confirm: settings.confirmBeforeSending) == .capture else { return false }
        notice = nil
        return true
    }

    /// Takes the photo in. With "Confirm before sending" on it is shown for review; with it off it is sent at once, and
    /// its deadline clock started at the shutter tap.
    ///
    /// - Parameter jpeg: `Data`, already scaled.
    /// - Returns: `Task<Void, Never>`, that of `ask(jpegs:tapped:)`, or one that ends at once when nothing was sent.
    @discardableResult
    func photoTaken(_ jpeg: Data) -> Task<Void, Never> {
        perform(capture.photo(jpeg))
    }

    /// Goes back to where the user was before the tap, with the reason on the banner.
    ///
    /// - Parameter problem: `CaptureFlow.Problem`, why no photo came.
    func photoFailed(_ problem: CaptureFlow.Problem = .noFrame) {
        perform(capture.captureFailed(problem))
    }

    /// Sends the pages under review as one ask. The deadline clock starts now.
    ///
    /// - Returns: `Task<Void, Never>`, that of `ask(jpegs:tapped:)`, or one that ends at once when nothing was sent.
    @discardableResult
    func sendPages() -> Task<Void, Never> {
        perform(capture.send())
    }

    /// Drops the photo on screen and shows the camera again.
    func retakePage() {
        capture.retake()
    }

    /// Shows the camera again for one more page, or says that the ask is full.
    func addPage() {
        perform(capture.addPage())
    }

    /// Goes back to the pages already taken, without another photo.
    func reviewPages() {
        capture.review()
    }

    /// Throws every page away.
    func discardPages() {
        capture.discard()
    }

    /// Does what a step of the capture asks for.
    ///
    /// - Parameter effect: `CaptureFlow.Effect`, what the step returned.
    /// - Returns: `Task<Void, Never>`, the ask's when pages were sent, else nothing to wait for.
    @discardableResult
    private func perform(_ effect: CaptureFlow.Effect) -> Task<Void, Never> {
        switch effect {
        case .none, .capture:
            break
        case .send(let pages, let tapped):
            return ask(jpegs: pages, tapped: tapped)
        case .notice(let problem):
            notice = .capture(problem)
        }
        return Self.nothing
    }

    // MARK: Asking

    /// Puts a new ask on top of the list and sends it, or puts it in line while another one waits for its answer.
    ///
    /// The list keeps 50. The oldest goes first, but never a question that still waits.
    ///
    /// - Parameters:
    ///   - jpegs: `[Data]`, its pages.
    ///   - tapped: `ContinuousClock.Instant`, when its deadline clock started.
    /// - Returns: `Task<Void, Never>`, ends when the ask is over, its review included; at once when it is in line, or
    ///   without a relay to call.
    @discardableResult
    func ask(jpegs: [Data], tapped: ContinuousClock.Instant) -> Task<Void, Never> {
        guard client != nil else {
            notice = .noRelay
            return Self.nothing
        }
        notice = nil
        let prepMs = Self.ms(since: tapped)
        let item = AskItem(
            id: UUID(), startedAt: Date().addingTimeInterval(-Double(prepMs) / 1000),
            deadline: settings.deadline, jpegs: jpegs, prepMs: prepMs, note: settings.note)
        asks.insert(item, at: 0)
        if asks.count > 50, let oldest = asks.lastIndex(where: { $0.phase != .waiting }) { asks.remove(at: oldest) }
        return send(item.id, tapped: tapped)
    }

    /// Asks a question that failed once more, as a new one: the same photos, time limit and note, a new countdown.
    ///
    /// The key is the same too. The relay runs an ask that failed once more, and replays one that it answered without
    /// this phone hearing of it: the words are not needed then.
    ///
    /// - Parameters:
    ///   - id: `UUID`, the ask.
    ///   - words: `String`, as typed, for the model: they go behind the note, cut like the custom instruction, in place
    ///     of those of the last try.
    /// - Returns: `Task<Void, Never>`, ends when the ask is over; at once when it is in line, when it did not fail, or
    ///   when its photos are gone (the model refused to answer).
    @discardableResult
    func retry(_ id: UUID, words: String = "") -> Task<Void, Never> {
        guard let index = asks.firstIndex(where: { $0.id == id }), case .failed = asks[index].phase,
            !asks[index].jpegs.isEmpty, client != nil
        else { return Self.nothing }
        notice = nil
        let old = asks[index]
        asks[index] = AskItem(
            id: id, startedAt: Date(), deadline: old.deadline, jpegs: old.jpegs, prepMs: old.prepMs, note: old.note,
            words: AppSettings.clean(words, limit: AppSettings.instructionLimit))
        return send(id, tapped: .now)
    }

    /// Sends an ask now, or puts it in line while another one waits for its answer.
    ///
    /// - Parameters:
    ///   - id: `UUID`, the ask, in `asks`.
    ///   - tapped: `ContinuousClock.Instant`, when its deadline clock started. It starts again when the ask leaves the
    ///     line.
    /// - Returns: `Task<Void, Never>`, ends when the ask is over; at once when it is in line.
    @discardableResult
    private func send(_ id: UUID, tapped: ContinuousClock.Instant) -> Task<Void, Never> {
        guard asking == nil else {
            queue.append(id)
            return Self.nothing
        }
        asking = id
        return Task { await run(id, tapped: tapped) }
    }

    /// Makes room once an ask has its answer, or is over: the next in line goes out, and its deadline clock starts.
    ///
    /// - Parameter id: `UUID`, the ask. When another one waits for its answer by now, nothing happens: the end of a
    ///   review says nothing about a question asked since.
    private func free(_ id: UUID) {
        guard asking == id else { return }
        asking = nil
        guard !queue.isEmpty else { return }
        let next = queue.removeFirst()
        if let index = asks.firstIndex(where: { $0.id == next }) { asks[index].startedAt = Date() }
        send(next, tapped: .now)
    }

    /// Says where a question stands in line, for its card.
    ///
    /// - Parameter id: `UUID`, the ask.
    /// - Returns: `String?`, nil for one that is not in line.
    func placeInLine(_ id: UUID) -> String? {
        guard let index = queue.firstIndex(of: id) else { return nil }
        return index == 0 ? "Next in line" : "Number \(index + 1) in line"
    }

    /// Runs one ask to its end, whatever that is.
    ///
    /// Two refusals are worth the same ask and the same key once more: a 404 (the relay no longer knows the session)
    /// and a 401 with a token that turns out to be good.
    ///
    /// - Parameters:
    ///   - id: `UUID`, the ask, in `asks`.
    ///   - tapped: `ContinuousClock.Instant`, when its deadline clock started.
    ///   - mayReopenSession: `Bool`, false after a 404 was answered with a new session.
    ///   - mayCheckToken: `Bool`, false after a 401 was checked.
    private func run(
        _ id: UUID, tapped: ContinuousClock.Instant, mayReopenSession: Bool = true, mayCheckToken: Bool = true
    ) async {
        guard let item = asks.first(where: { $0.id == id }), let relay = activeRelay, let token = tokens[relay.id]
        else { return free(id) }
        let client = RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
        do {
            let session = try await ensureSession(client)
            for try await event in client.ask(
                sessionID: session, jpegs: item.jpegs, deadline: item.deadline, key: id,
                prepMs: item.prepMs, note: item.sentNote, retryDelays: timing.askRetryDelays)
            {
                apply(event, to: id, tapped: tapped)
            }
            if Task.isCancelled { return free(id) }  // the stream of a cancelled task ends without an error
            // `done` made room, and is not repeated here: by now the same ask may wait for the answer of its retry.
            if case .online = status {} else { await refreshStatus() }  // it answered: show it as online again
        } catch {
            // Its session was left meanwhile: how it ends says nothing about the relay and the session in use now.
            guard asks.contains(where: { $0.id == id }) else { return }
            if isCancellation(error) { return free(id) }
            let refusal = (error as? RelayError)?.status
            if refusal == 404, mayReopenSession {
                sessionID = nil  // the relay no longer knows this session (restarted or purged): open a new one
                return await run(id, tapped: tapped, mayReopenSession: false, mayCheckToken: mayCheckToken)
            }
            if refusal == 401 {
                // Final only if `GET /v1/me` says so too. A good token: the same ask, the same key, once more.
                var checked = false
                if mayCheckToken {
                    do {
                        try await confirmToken(token, on: relay)
                        checked = true
                    } catch let second {
                        if isCancellation(second) { return free(id) }
                    }
                } else {
                    notice = .stillRefused
                }
                if checked {
                    return await run(id, tapped: tapped, mayReopenSession: mayReopenSession, mayCheckToken: false)
                }
                fail(id, notice?.text ?? error.localizedDescription)
            } else {
                if error is URLError { status = .offline }
                fail(id, error.localizedDescription)
            }
        }
    }

    /// Marks an ask as failed and makes room for the next. Nothing happens when it is no longer on the list.
    ///
    /// - Parameters:
    ///   - id: `UUID`, the ask.
    ///   - message: `String`, what its card says.
    private func fail(_ id: UUID, _ message: String) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].phase = .failed(message)
        free(id)
    }

    /// Applies an event to its ask, makes room for the next once the answer is out or the ask is over, and speaks the
    /// answer when the setting is on.
    ///
    /// - Parameters:
    ///   - event: `AskEvent`
    ///   - id: `UUID`, the ask. One that is no longer on the list takes no event.
    ///   - tapped: `ContinuousClock.Instant`, when its deadline clock started.
    private func apply(_ event: AskEvent, to id: UUID, tapped: ContinuousClock.Instant) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        let effect = asks[index].apply(event, elapsedMs: Self.ms(since: tapped))
        if effect.freesSlot { free(id) }  // the next question goes out while the review streams
        if settings.speakAnswers, let answer = effect.speak { environment.speak(answer) }
    }

    // MARK: Photos the relay could not store

    /// Sends the photos of an answered ask again: the same ask with the same key, which the relay replays without the
    /// model and whose photos it stores.
    ///
    /// The answer is on the card, so nothing of the replay is shown or spoken, and nothing waits for it: it goes out
    /// beside the question asked now. When it fails, the card asks again what to do.
    ///
    /// - Parameter id: `UUID`, the ask.
    /// - Returns: `Task<Void, Never>`, ends when the relay has said whether it has them; at once when none are missing.
    @discardableResult
    func resendPhotos(_ id: UUID) -> Task<Void, Never> {
        guard let index = asks.firstIndex(where: { $0.id == id }), asks[index].photosMissing, !asks[index].isResending
        else { return Self.nothing }
        asks[index].isResending = true
        let item = asks[index]
        return Task {
            let stored = try? await authorized { client in
                var stored = false
                let session = try await self.ensureSession(client)
                for try await event in client.ask(
                    sessionID: session, jpegs: item.jpegs, deadline: item.deadline, key: id,
                    prepMs: item.prepMs, note: item.sentNote, retryDelays: self.timing.askRetryDelays)
                {
                    if case .done(let result) = event { stored = result.photosStored != false }
                }
                return stored
            }
            guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
            asks[index].isResending = false
            if stored == true { asks[index].jpegs = [] }
        }
    }

    /// Gives up on the photos the relay could not store. The answer stays on the card.
    ///
    /// - Parameter id: `UUID`, the ask.
    func dropPhotos(_ id: UUID) {
        guard let index = asks.firstIndex(where: { $0.id == id }), asks[index].photosMissing else { return }
        asks[index].jpegs = []
    }

    /// Measures the time since an instant, on a clock that nobody can set.
    ///
    /// - Parameter instant: `ContinuousClock.Instant`
    /// - Returns: `Int`, whole milliseconds.
    static func ms(since instant: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - instant) / .milliseconds(1))
    }
}
