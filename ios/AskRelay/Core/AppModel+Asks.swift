//  AppModel+Asks.swift — answer mode: the session, the photo on its way to an ask, the ask stream.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension AppModel {
    // MARK: Session

    func resetSession() {
        sessionID = nil
        asks = []
        profiles = [:]
        provider = nil
        status = .unknown
        capture.discard()
        historyTask?.cancel()
        searchTask?.cancel()
        history = HistoryState()
    }

    @discardableResult
    func newSession() -> Task<Void, Never> {
        if let client, let sessionID { Task { await client.endSession(sessionID) } }
        resetSession()
        return Task { await prepare() }
    }

    /// Called when answer mode appears: check the relay, open the session, keep connections warm.
    /// The session exists before the first tap, so the first ask doesn't pay for it.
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

    func pause() {
        warmTask?.cancel()
    }

    private func refreshStatus() async {
        guard let client else { return }
        status = (try? await client.health()).map { .online($0.ms) } ?? .offline
    }

    private func ensureSession(_ client: RelayClient) async throws -> UUID {
        if let sessionID { return sessionID }
        let info = try await client.createSession(deviceLabel: environment.deviceLabel, subject: settings.subject,
                                                  locale: Locale.current.identifier)
        sessionID = info.sessionId
        profiles = info.profiles
        provider = info.provider
        deadlines = info.deadlines
        if !deadlines.contains(settings.deadline) { settings.deadline = Int(info.defaultDeadlineS) }
        return info.sessionId
    }

    // MARK: LLM settings

    /// Commits the subject draft. An unchanged subject does nothing; a new one forgets the session,
    /// so the next `prepare()` or ask opens a session that carries it.
    func setSubject(_ text: String) {
        if settings.setSubject(text) { sessionID = nil }
    }

    /// Commits the instruction draft: it is part of the note of the next ask.
    func setInstruction(_ text: String) {
        _ = settings.setInstruction(text)
    }

    /// The relay's built-in demo model answers the same four answers whatever is asked.
    var isDemoModel: Bool {
        provider == "fake"
    }

    /// The iPad relay ignores the subject and the instruction: their fields are disabled.
    var usesSubjectAndInstruction: Bool {
        activeRelay?.kind != "ipad"
    }

    /// The banner on top of LLM settings, when nothing on that screen can change the answers.
    var llmNote: String? {
        if isDemoModel {
            return "This relay runs the built-in demo model. It gives four canned answers in turn (B, Au, C, Molière) whatever the "
                + "photo shows, so nothing on this screen changes them. For real answers set LLM_PROVIDER and a key in .env on the "
                + "Mac and restart both relays (Run and test guide, section 9)."
        }
        return usesSubjectAndInstruction ? nil : "The iPad relay does not use the subject or the instruction."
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

    /// The shutter tap, or a photo picked from the library. True: take (or load) the photo now,
    /// then call `photoTaken(_:)` or `photoFailed(_:)`. False: not now (an ask still waits and
    /// photos are sent at once, or a photo is already on its way).
    func shutter() -> Bool {
        guard capture.shutter(confirm: settings.confirmBeforeSending, busy: isAsking) == .capture else { return false }
        notice = nil
        return true
    }

    /// The photo is there. With "Confirm before sending" on it is shown for review; with it off it
    /// is sent at once, and its deadline clock started at the shutter tap.
    @discardableResult
    func photoTaken(_ jpeg: Data) -> Task<Void, Never> {
        perform(capture.photo(jpeg, busy: isAsking))
    }

    func photoFailed(_ problem: CaptureFlow.Problem = .noFrame) {
        perform(capture.captureFailed(problem))
    }

    /// Send: the pages go out as one ask and the deadline clock starts now.
    @discardableResult
    func sendPages() -> Task<Void, Never> {
        perform(capture.send(busy: isAsking))
    }

    func retakePage() {
        capture.retake()
    }

    func addPage() {
        perform(capture.addPage())
    }

    func reviewPages() {
        capture.review()
    }

    func discardPages() {
        capture.discard()
    }

    @discardableResult
    private func perform(_ effect: CaptureFlow.Effect) -> Task<Void, Never> {
        switch effect {
        case .none, .capture:
            break
        case .send(let pages, let tapped):
            guard beginAsk() else {
                notice = .noRelay  // `capture` only sends when no ask waits: what is missing is the relay
                break
            }
            return ask(jpegs: pages, tapped: tapped)
        case .notice(let problem):
            notice = .capture(problem)
        }
        return Self.nothing
    }

    // MARK: Asking

    /// Claims the single ask slot. The caller then calls `ask` or `cancelAsk`.
    func beginAsk() -> Bool {
        guard !isAsking, activeRelay != nil else { return false }
        isAsking = true
        notice = nil
        return true
    }

    func cancelAsk(_ reason: Notice) {
        isAsking = false
        notice = reason
    }

    @discardableResult
    func ask(jpegs: [Data], tapped: ContinuousClock.Instant) -> Task<Void, Never> {
        guard client != nil else {
            cancelAsk(.noRelay)
            return Self.nothing
        }
        let prepMs = Self.ms(since: tapped)
        let item = AskItem(id: UUID(), startedAt: Date().addingTimeInterval(-Double(prepMs) / 1000),
                           deadline: settings.deadline, jpegs: jpegs, prepMs: prepMs, note: settings.note)
        asks.insert(item, at: 0)
        if asks.count > 50 { asks.removeLast() }
        return Task { await run(item.id, tapped: tapped) }
    }

    @discardableResult
    func retry(_ id: UUID) -> Task<Void, Never> {
        guard let index = asks.firstIndex(where: { $0.id == id }), !asks[index].jpegs.isEmpty, client != nil, beginAsk() else {
            return Self.nothing
        }
        asks[index].phase = .waiting
        asks[index].timedOut = false
        return Task { await run(id, tapped: .now) }  // the same key: the relay never answers twice
    }

    private func run(_ id: UUID, tapped: ContinuousClock.Instant, mayReopenSession: Bool = true, mayCheckToken: Bool = true) async {
        guard let item = asks.first(where: { $0.id == id }), let relay = activeRelay, let token = tokens[relay.id] else {
            isAsking = false
            return
        }
        let client = RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
        do {
            let session = try await ensureSession(client)
            for try await event in client.ask(sessionID: session, jpegs: item.jpegs, deadline: item.deadline, key: id,
                                              prepMs: item.prepMs, note: item.note, retryDelays: timing.askRetryDelays) {
                apply(event, to: id, tapped: tapped)
            }
            if case .online = status {} else { await refreshStatus() }  // it answered: show it as online again
        } catch {
            if isCancellation(error) {
                isAsking = false
                return
            }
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
                        if isCancellation(second) {
                            isAsking = false
                            return
                        }
                    }
                } else {
                    notice = .stillRefused
                }
                if checked { return await run(id, tapped: tapped, mayReopenSession: mayReopenSession, mayCheckToken: false) }
                fail(id, notice?.text ?? error.localizedDescription)
            } else {
                fail(id, error.localizedDescription)
                if error is URLError { status = .offline }
            }
        }
        isAsking = false
    }

    private func fail(_ id: UUID, _ message: String) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].phase = .failed(message)
    }

    private func apply(_ event: AskEvent, to id: UUID, tapped: ContinuousClock.Instant) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        let effect = asks[index].apply(event, elapsedMs: Self.ms(since: tapped))
        if effect.freesSlot { isAsking = false }  // the next question can be asked while the review streams
        if settings.speakAnswers, let answer = effect.speak { environment.speak(answer) }
    }

    static func ms(since instant: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - instant) / .milliseconds(1))
    }
}

extension ExplanationLanguage {
    /// The row of the language picker in LLM settings.
    var label: String {
        switch self {
        case .question: "Same as the question"
        case .english: "English"
        case .french: "French"
        }
    }
}
