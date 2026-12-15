//  AppModel+Asks.swift — answer mode: the session, the photo on its way to an ask, the ask stream.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension AppModel {
    // MARK: Session

    /// Forgets the session and what belonged to it: its asks, those in line too, photos not sent yet, the history. The
    /// relay is not told.
    ///
    /// Whoever leaves a session passes through here: `newSession`, `select` and `finishSignIn` before `prepare` opens
    /// the next one, `remove` and `endSignIn` when the relay in use is taken off the phone or its sign-in is over. All
    /// of it happens in one go on the main actor, where only one thing runs at a time, so no screen ever draws half of
    /// the old state. A question that is still on its way is not stopped: its `run` goes on reading the reply, but
    /// `apply` no longer finds its card and drops the events. The tasks that load the history and search in it are
    /// cancelled, so that an old list cannot land in the new state.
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
    /// The button for a new session in `SettingsView` leads here. Two tasks begin: one tells the relay that the old
    /// session is over, and nobody waits for that; the other runs `prepare` for the new one. In between, `resetSession`
    /// empties the screens. The id of the old session is read before that, because afterwards it is gone.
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
    ///
    /// `AnswerView.activate` calls it after it has started the camera, and `newSession`, `select` and `finishSignIn`
    /// call it whenever a new session is needed. Its steps follow one another: `refreshStatus` asks whether the relay
    /// is there, `ensureSession` opens the session, and last comes `warmTask`. That one is a task of its own, which
    /// calls `RelayClient.warm` at once and then every 25 seconds until `pause` cancels it. When the answer screen is
    /// left while all this still runs, `AnswerView.activate` notices it at the end and calls `pause` itself.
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
    ///
    /// `AnswerView.deactivate` calls this when the answer screen goes away. `finishSignIn`, `remove` and `endSignIn`
    /// call it when the relay in use changes. Earlier, `prepare` started the task that calls `warm` every 25 seconds.
    /// That task sees the cancel at its next step and ends by itself; an ask that is under way is not touched.
    func pause() {
        warmTask?.cancel()
    }

    /// Checks the active relay and its round trip, into `status`.
    ///
    /// This is the first step of `prepare`, which opens no session when the relay does not answer. `run` comes here
    /// after a question that went well, if the relay was not shown as online at that moment. `RelayClient.health` makes
    /// the request and measures the time. The dot and the milliseconds over the camera picture follow `status` by
    /// themselves.
    private func refreshStatus() async {
        guard let client else { return }
        status = (try? await client.health()).map { .online($0.ms) } ?? .offline
    }

    /// Gives the open session, or opens one.
    ///
    /// A new session also says what its relay offers: a time limit it does not have is replaced by its default.
    ///
    /// Usually `prepare` comes here first, so `run` finds the id ready and loses no time before the ask. `resendPhotos`
    /// needs the id as well. `RelayClient.createSession` makes the request, and the main actor is free while the relay
    /// answers. The user may choose another relay in that gap, and so the address is compared before anything is kept.
    /// When a question is sent while `prepare` is still waiting in here, both open a session: each is good, and the one
    /// that comes back last is used from then on. The provider, the models and the time limits feed the settings
    /// screens.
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
    /// The text comes from `LLMSettingsView.commit`, on Return and again when the screen closes, so the same one often
    /// arrives twice. `AppSettings.setSubject` cleans it and says whether it is new. The changed `settings` are stored
    /// on the phone at once, but no request leaves here. The cards on the answer screen stay, because only the id of
    /// the session is dropped.
    ///
    /// - Parameter text: `String`, as typed.
    func setSubject(_ text: String) {
        if settings.setSubject(text) { sessionID = nil }
    }

    /// Commits the instruction draft: it is part of the note of the next ask.
    ///
    /// `LLMSettingsView.commit` calls it right after `setSubject`. Unlike the subject it costs no new session: `ask`
    /// reads it through `settings.note` for each new question. A question that is already on the list keeps the note it
    /// was made with.
    ///
    /// - Parameter text: `String`, as typed.
    func setInstruction(_ text: String) {
        _ = settings.setInstruction(text)
    }

    /// Whether the relay runs its built-in demo model, which answers the same four answers whatever is asked.
    ///
    /// `llmNote` reads this to warn on the LLM settings screen. The value is known once `ensureSession` has opened a
    /// session, because the relay names its model there.
    var isDemoModel: Bool {
        provider == "fake"
    }

    /// Whether the subject reaches the model. `RelayCore` ignores it, on an iPad or iPhone in Relay mode and in direct
    /// mode: the field is disabled.
    ///
    /// `LLMSettingsView` reads this to make its subject field grey, and `llmNote` reads it for its warning once direct
    /// mode and the demo model are ruled out. A saved relay's kind was stored when the phone was paired with it or
    /// signed in. In direct mode `activeRelay` is `RelayProfile.direct`, whose kind is "direct".
    var usesSubject: Bool {
        !["ipad", "iphone", "direct"].contains(activeRelay?.kind)
    }

    /// The banner on top of LLM settings, when nothing on that screen can change the answers.
    ///
    /// `LLMSettingsView` shows it as a warning in its first row. `isDirect` is asked first: in direct mode the warning
    /// sends the user to the provider in Settings when the demo model answers, and otherwise says that the subject is
    /// not used. Then comes `isDemoModel`, because the demo model makes the whole screen pointless, and last
    /// `usesSubject`. As long as no session has been opened the provider is not known, and nothing is said about the
    /// demo model.
    var llmNote: String? {
        if isDirect {
            return isDemoModel
                ? "The demo model gives the same answer whatever the photo shows. For real answers choose a provider in "
                    + "Settings, under Direct mode."
                : "Direct mode does not use the subject."
        }
        if isDemoModel {
            return
                "This relay runs the built-in demo model. It gives four canned answers in turn (B, Au, C, Molière) whatever the "
                + "photo shows, so nothing on this screen changes them. For real answers set LLM_PROVIDER and a key in .env on the "
                + "Mac and restart both relays (Run and test guide, section 9)."
        }
        return usesSubject ? nil : "This relay does not use the subject."
    }

    // MARK: Taking the photo

    /// "Send to Mac" / "Send to iPad": the label follows the active relay. In direct mode there is none to name.
    ///
    /// `AnswerControls` gives it to the check mark, the button that calls `sendPages`. The button shows only its
    /// symbol, so these words are what VoiceOver reads aloud.
    var sendLabel: String {
        switch activeRelay?.kind {
        case "ipad": "Send to iPad"
        case "iphone": "Send to iPhone"
        case "direct": "Send"
        default: "Send to Mac"
        }
    }

    /// The shutter tap, or a photo picked from the library: may a photo be taken now?
    ///
    /// The way from a tap to an answer begins here. `PhotoTaker.shoot` asks it when the photo button is tapped,
    /// `PhotoTaker.use` when a picture was chosen from the library. After a yes `PhotoTaker` makes the JPEG, for the
    /// camera in a task in the background, and comes back with `photoTaken` or `photoFailed`. `CaptureFlow.shutter`
    /// makes the decision and notes the moment of the tap, from which the time limit counts when the photo is sent at
    /// once. Taps are handled one after the other on the main actor, so a second one finds the first photo on its way
    /// and gets a no.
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
    /// When the JPEG is ready, `PhotoTaker` hands it over here, always after `shutter` has said yes.
    /// `CaptureFlow.photo` takes the picture in and returns what has to follow, and `perform` carries that out. With
    /// the confirmation on, the way stops here until the check mark calls `sendPages`; with it off, `ask` starts in the
    /// same step. The app does not wait for the returned task, but the tests do.
    ///
    /// - Parameter jpeg: `Data`, already scaled.
    /// - Returns: `Task<Void, Never>`, that of `ask(jpegs:tapped:)`, or one that ends at once when nothing was sent.
    @discardableResult
    func photoTaken(_ jpeg: Data) -> Task<Void, Never> {
        perform(capture.photo(jpeg))
    }

    /// Goes back to where the user was before the tap, with the reason on the banner.
    ///
    /// Without a JPEG `PhotoTaker` comes here instead of going to `photoTaken`: the camera had no picture yet, or a
    /// photo could not be read. `CaptureFlow.captureFailed` goes back one step and returns the reason, which `perform`
    /// puts into `notice`. `NoticeBanner` shows it, and the next tap that `shutter` allows clears it.
    ///
    /// - Parameter problem: `CaptureFlow.Problem`, why no photo came.
    func photoFailed(_ problem: CaptureFlow.Problem = .noFrame) {
        perform(capture.captureFailed(problem))
    }

    /// Sends the pages under review as one ask. The deadline clock starts now.
    ///
    /// The check mark in `AnswerControls` calls it while a photo is under review. `CaptureFlow.send` hands out the
    /// pages and goes back to the live camera, then `perform` gives them to `ask`. All this is done before the relay
    /// has heard of the question, so the user can aim at the next one at once.
    ///
    /// - Returns: `Task<Void, Never>`, that of `ask(jpegs:tapped:)`, or one that ends at once when nothing was sent.
    @discardableResult
    func sendPages() -> Task<Void, Never> {
        perform(capture.send())
    }

    /// Drops the photo on screen and shows the camera again.
    ///
    /// The Retake button of `AnswerControls` calls it while a photo is under review. `CaptureFlow.retake` does the
    /// work, and `CameraArea` shows the live picture again because it follows `capture`. Nothing was sent yet, so the
    /// relay never hears of the dropped photo.
    func retakePage() {
        capture.retake()
    }

    /// Shows the camera again for one more page, or says that the ask is full.
    ///
    /// The Add page button of `AnswerControls` calls it. That button is grey once a question is full, so the refusal
    /// that `perform` would put on the banner is only a safeguard. Afterwards the shutter works as before, and
    /// `CaptureFlow.photo` puts the new picture behind the earlier ones.
    func addPage() {
        perform(capture.addPage())
    }

    /// Goes back to the pages already taken, without another photo.
    ///
    /// `AnswerControls` shows its button for this while the camera aims and some pages are kept: after `addPage`, or
    /// after `retakePage` when earlier ones are left. Back in the review, `sendPages` can send them as they are.
    func reviewPages() {
        capture.review()
    }

    /// Throws every page away.
    ///
    /// The button Discard all in `AnswerControls` calls it. It can be tapped while a photo is still being made:
    /// `photoTaken` then comes too late, and `CaptureFlow.photo` drops the picture. `resetSession` empties the pages in
    /// the same way when the session is left.
    func discardPages() {
        capture.discard()
    }

    /// Does what a step of the capture asks for.
    ///
    /// `photoTaken`, `photoFailed`, `sendPages` and `addPage` come here with what `CaptureFlow` has returned. The flow
    /// only decides, and this is where a decision becomes an ask or a sentence on the banner. `shutter` does not pass
    /// through here, because its answer goes straight back to `PhotoTaker`.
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
    /// As soon as the pages are to be sent, `perform` comes here. The time limit and the note are copied into the new
    /// `AskItem`, so a later change of the settings does not touch this question. `AnswerView` shows its card at once,
    /// and the clock of the card begins at the tap. The id made here goes to the relay as the Idempotency-Key, the mark
    /// by which the relay recognises a request that comes twice. Last of all `send` decides whether the question leaves
    /// now or waits.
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
    /// Try again on a failed card opens `TryAgainSheet`, and its Send button calls this with what was typed. The fresh
    /// `AskItem` takes the place of the old one, so the card does not move in the list. `send` then treats it like any
    /// other question, and it may have to wait in line. A second tap changes nothing, because the ask is no longer
    /// failed by then.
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
    /// `ask` and `retry` call it for the user, and `free` for the next question in line. `asking` names the question
    /// that waits for its answer, and it is set before the task with `run` has even begun: two questions can never both
    /// find the way free. A question that must wait goes to the end of `queue`. Its card shows the place from
    /// `placeInLine` until `free` takes it out again.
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
    /// Three ways lead here: `apply` when the answer has arrived, `fail` when the ask went wrong, and `run` when it was
    /// cancelled. If somebody waits in line, it ends by calling `send`, which starts a new task for that question.
    /// Everything runs on the main actor, so a new tap cannot slip in between making room and filling it.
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
    /// `AskCard` asks for it as long as a question has no answer: with a place it writes that, without one it draws the
    /// countdown. `AnswerView` lets VoiceOver say it when a question joins the line. Nobody has to tell the cards when
    /// the line moves, because `queue` is observed and SwiftUI draws them again after `free`.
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
    /// `send` starts it in a task of its own on the main actor, which it gives back at every wait, so the screens stay
    /// alive. `ensureSession` comes first and usually has the id ready since `prepare`; then `RelayClient.ask` sends
    /// the photos, and each event that comes back goes to `apply`. In direct mode the relay is `RelayProfile.direct`:
    /// `DirectTransport` gives the request to a `RelayCore` inside the app, which calls the provider itself. `apply`
    /// makes room at the answer already, so this one can still be reading its review while a second `run` is under way.
    /// A failure ends in `fail`, but a 401 goes to `confirmToken` first, the same check that `authorized` makes for the
    /// other calls. No screen keeps the task, so leaving the tab does not stop a question. Should the task be cancelled
    /// all the same, the card stays as it is and `free` lets the next one go.
    ///
    /// - Parameters:
    ///   - id: `UUID`, the ask, in `asks`.
    ///   - tapped: `ContinuousClock.Instant`, when its deadline clock started.
    ///   - mayReopenSession: `Bool`, false after a 404 was answered with a new session.
    ///   - mayCheckToken: `Bool`, false after a 401 was checked.
    private func run(
        _ id: UUID, tapped: ContinuousClock.Instant, mayReopenSession: Bool = true, mayCheckToken: Bool = true
    ) async {
        guard let item = asks.first(where: { $0.id == id }), let relay = activeRelay, let token = token(of: relay)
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
    /// `run` ends here when the relay has refused the ask, or when the last attempt to reach it is used up. An ask that
    /// the relay itself reports as failed takes another way: it arrives in `apply` as a `done` event. The card shows
    /// the message with Try again under it, because the photos are still kept. `free` is the last step, so one failure
    /// never holds up the line.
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
    /// The events come from `run`, one by one, in the order in which the relay sent them. `AskItem.apply` changes the
    /// card and returns what else has to happen, and this carries it out. `free` comes before the speech, so nothing
    /// holds the next question back. `environment.speak` ends in `Speaker.say` on a phone, and in a plain list in the
    /// tests. An event of a session that was left finds no card, because `resetSession` has emptied the list.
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
    /// On `AskCard` the Try again button under an answer whose photos are missing calls it, and `isResending` hides
    /// that button until the relay has spoken. It does not pass through `send`, so it never touches `asking` or
    /// `queue`. On the Mac `create_ask` finds the key, and `replay` stores what is missing before it sends `done`, the
    /// only event that is read here. The request goes through `authorized`, which asks `confirmToken` about a refused
    /// token and sends the request once more when the token is good. `run` makes the same check by itself, in its own
    /// `catch`.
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
    /// The Quit button of `AskCard` calls it, next to the one for `resendPhotos`. The photos are only let go on this
    /// phone: the relay is not told, and its history keeps the question without the missing pictures. From then on
    /// `photosMissing` is false, and the card stops asking.
    ///
    /// - Parameter id: `UUID`, the ask.
    func dropPhotos(_ id: UUID) {
        guard let index = asks.firstIndex(where: { $0.id == id }), asks[index].photosMissing else { return }
        asks[index].jpegs = []
    }

    /// Measures the time since an instant, on a clock that nobody can set.
    ///
    /// `ask` measures with it how long the photos took from the tap until they were ready, and the relay stores that
    /// number. `apply` measures at every event, and the value at the answer becomes the time on the card.
    ///
    /// - Parameter instant: `ContinuousClock.Instant`
    /// - Returns: `Int`, whole milliseconds.
    static func ms(since instant: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - instant) / .milliseconds(1))
    }
}
