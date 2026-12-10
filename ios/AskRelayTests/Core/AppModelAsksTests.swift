//  AppModelAsksTests.swift — answer mode: the session, take photo → confirm → send, and the ask
//  stream with its retries.

import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import AskRelay

@MainActor
struct AppModelAsksTests {
    let bench = Bench()
    let page = Data("page-1".utf8)

    private func answering() -> AppModel {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .stream(Samples.askStreamLines))
        return model
    }

    private var asksSent: [URLRequest] { bench.sent("POST", Bench.asksPath) }

    /// One ask the way the capture flow starts it: the slot is claimed first.
    private func asked(_ model: AppModel) -> Task<Void, Never> {
        #expect(model.beginAsk())
        return model.ask(jpegs: [page], tapped: .now)
    }

    // MARK: Session

    @Test func prepareChecksTheRelayAndOpensTheSessionBeforeTheFirstTap() async {
        let (model, _) = bench.signedIn()
        model.setSubject(" culture générale ")
        await model.prepare()
        model.pause()
        #expect(model.status.isOnline && model.provider == "fake" && model.isDemoModel)
        #expect(model.deadlines == [5, 10, 30, 60] && model.profiles["10"] == "fake")
        let created = bench.sent("POST", "/v1/sessions")
        #expect(created.count == 1 && bench.bearer(created.first) == "Bearer tok-1")
        #expect(created.first?.jsonBody?["subject"] == "culture générale" && created.first?.jsonBody?["device_label"] == "iPhone de test")

        await model.prepare()  // the session is already open
        model.pause()
        #expect(bench.sent("POST", "/v1/sessions").count == 1)
    }

    @Test func theConnectionsAreKeptWarmUntilAnswerModeIsLeft() async throws {
        let (model, _) = bench.signedIn()
        model.timing.warmInterval = .milliseconds(1)
        await model.prepare()
        for _ in 0..<2000 where bench.sent("POST", "/v1/warm").count < 3 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(bench.sent("POST", "/v1/warm").count >= 3)

        model.pause()
        // The loop's own task must be over: counting requests for a while would prove nothing on a busy machine.
        guard let loop = model.warmTask, loop.isCancelled else {
            Issue.record("pause() did not cancel the warm loop")
            model.warmTask?.cancel()
            return
        }
        await loop.value
        let after = bench.sent("POST", "/v1/warm").count
        try await Task.sleep(for: .milliseconds(3))
        #expect(bench.sent("POST", "/v1/warm").count == after)
    }

    @Test func aRelayThatDoesNotAnswerIsShownOffline() async {
        let relay = bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac))
        bench.transport.on("GET", "/healthz", .failure(URLError(.cannotConnectToHost)))
        let model = bench.model()
        await model.prepare()
        model.pause()
        #expect(model.status == .offline && model.status.text == "offline" && bench.sent("POST", "/v1/sessions").isEmpty)
        #expect(model.route == .tabs && model.tokens[relay.id] == "tok-1" && model.notice == nil)
    }

    @Test func aTimeLimitTheRelayDoesNotOfferFallsBackToItsDefault() async {
        bench.defaults.set(45, forKey: "deadline")
        let (model, _) = bench.signedIn()
        await model.prepare()
        model.pause()
        #expect(model.settings.deadline == 10 && bench.model().settings.deadline == 10)
    }

    // MARK: Take photo, confirm, send

    @Test func withConfirmationThePhotoWaitsForSend() async {
        let model = answering()
        #expect(model.settings.confirmBeforeSending && model.sendLabel == "Send to Mac")
        #expect(model.shutter() && model.capture.phase == .capturing)
        await model.photoTaken(page).value
        #expect(model.capture.phase == .reviewing && model.capture.pages == [page] && model.capture.shots == 1)
        #expect(asksSent.isEmpty && !model.isAsking && model.asks.isEmpty)

        let task = model.sendPages()
        #expect(model.isAsking && model.asks.count == 1 && model.capture.phase == .aiming && model.capture.pages.isEmpty)
        await task.value
        model.pause()
        #expect(asksSent.count == 1 && asksSent.first?.bodyText.contains("page-1") == true)
        #expect(model.asks.first?.phase == .done && !model.isAsking)
    }

    @Test func withoutConfirmationThePhotoIsSentTheMomentItIsTaken() async {
        let model = answering()
        model.settings.confirmBeforeSending = false
        #expect(model.shutter())
        let task = model.photoTaken(page)
        #expect(model.isAsking && model.capture.phase == .aiming)
        #expect(!model.shutter())  // one request at a time: the shutter waits for the answer
        await task.value
        model.pause()
        #expect(asksSent.count == 1 && model.asks.first?.answers.map(\.answer) == ["B"] && model.shutter())
    }

    @Test func sendWaitsWhileAnAskStillWaitsForItsAnswer() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .stream(Array(Samples.askStreamLines.prefix(2)), then: .hang))
        #expect(model.shutter())
        model.photoTaken(page)
        let first = model.sendPages()
        for _ in 0..<2000 where asksSent.isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(model.isAsking && asksSent.count == 1)

        #expect(model.shutter())  // with confirmation on, the next photo can be taken meanwhile
        model.photoTaken(Data("page-2".utf8))
        await model.sendPages().value
        #expect(asksSent.count == 1 && model.capture.pages.count == 1 && model.capture.phase == .reviewing)  // kept for later
        first.cancel()
    }

    @Test func retakeAddPageAndThePageLimit() async {
        let model = answering()
        for number in 1...4 {
            #expect(model.shutter())
            model.photoTaken(Data("page-\(number)".utf8))
            if number < 4 { model.addPage() }
        }
        #expect(model.capture.pages.count == 4 && !model.capture.canAddPage)
        model.addPage()
        #expect(model.notice == .capture(.pageLimit) && model.capture.phase == .reviewing)
        model.retakePage()
        #expect(model.capture.pages.count == 3 && model.capture.phase == .aiming)
        model.reviewPages()
        #expect(model.capture.phase == .reviewing)

        await model.sendPages().value
        model.pause()
        let body = asksSent.first?.bodyText ?? ""
        #expect(["page-1", "page-2", "page-3"].allSatisfy(body.contains) && !body.contains("page-4"))

        #expect(model.shutter())
        model.photoFailed()
        #expect(model.notice == .capture(.noFrame) && model.capture.phase == .aiming)
        #expect(model.shutter() && model.notice == nil)  // the next tap clears it
        model.photoFailed(.unreadablePhoto)
        #expect(model.notice?.text == "That photo could not be read.")
        model.discardPages()
        #expect(model.capture.pages.isEmpty)
    }

    // MARK: The ask

    @Test func anAskShowsTheAnswerThenTheReviewAndFreesTheSlot() async throws {
        let model = answering()
        model.settings.speakAnswers = true
        model.settings.deadline = 30
        await asked(model).value
        model.pause()

        let item = try #require(model.asks.first)
        #expect(item.phase == .done && item.answers.map(\.answer) == ["B"] && item.questions.first?.answerText == "Canberra")
        #expect(item.deadline == 30 && item.ttfaMs == 61 && item.model == "fake" && item.jpegs.isEmpty && !item.late)
        #expect(!model.isAsking && bench.spoken.value == ["B"] && model.status.isOnline)
        let request = try #require(asksSent.first)
        #expect(bench.bearer(request) == "Bearer tok-1" && request.value(forHTTPHeaderField: "Idempotency-Key") == item.id.uuidString.lowercased())
        #expect(request.bodyText.contains("name=\"deadline_s\"\r\n\r\n30") && !request.bodyText.contains("name=\"note\""))
    }

    @Test func theAnswerFreesTheSlotWhileTheReviewStillStreams() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .stream(Array(Samples.askStreamLines.prefix(4)), then: .hang))
        let task = asked(model)
        #expect(model.isAsking && !model.beginAsk())  // the slot is taken until the answer is out
        for _ in 0..<2000 where model.asks.first?.phase != .answered { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(model.asks.first?.phase == .answered && !model.isAsking)
        #expect(bench.spoken.value.isEmpty)  // "Speak answers" is off
        task.cancel()
    }

    @Test func theNoteCarriesTheLanguageAndTheInstruction() async {
        let model = answering()
        model.settings.explanationLanguage = .french
        model.setInstruction("Be brief.")
        await asked(model).value
        model.pause()
        #expect(asksSent.first?.bodyText.contains(
            "name=\"note\"\r\n\r\nAnswer the question(s) in the photo. Write the explanations in French. Be brief.\r\n") == true)
        #expect(model.asks.first?.note == "Answer the question(s) in the photo. Write the explanations in French. Be brief.")
    }

    @Test func aSessionTheRelayForgotIsReopenedOnceAndTheSameKeyIsSent() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(404, detail: "unknown session"), .stream(Samples.askStreamLines))
        await asked(model).value
        model.pause()
        #expect(bench.sent("POST", "/v1/sessions").count == 2 && asksSent.count == 2)
        #expect(Set(asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
        #expect(model.asks.first?.phase == .done && !model.isAsking)
    }

    @Test func aSessionIsReopenedOnlyOnce() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(404, detail: "unknown session"))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.sent("POST", "/v1/sessions").count == 2)
        #expect(model.asks.first?.phase == .failed("unknown session (404)") && !model.isAsking)
    }

    @Test func aBrokenConnectionFailsTheAskAndRetrySendsTheSameKey() async {
        let (model, _) = bench.signedIn()
        await model.prepare()
        model.pause()
        bench.transport.on("POST", Bench.asksPath, .failure(URLError(.networkConnectionLost)),
                           .failure(URLError(.networkConnectionLost)), .failure(URLError(.networkConnectionLost)),
                           .stream(Samples.askStreamLines))
        await asked(model).value
        #expect(asksSent.count == 3 && model.status == .offline && !model.isAsking)  // the stream's own three attempts
        guard case .failed = model.asks.first?.phase else {
            Issue.record("the ask should have failed")
            return
        }
        #expect(model.asks.first?.jpegs == [page])  // kept for the retry

        let id = model.asks[0].id
        await model.retry(id).value
        #expect(asksSent.count == 4 && Set(asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
        #expect(model.asks.first?.phase == .done && model.status.isOnline && model.asks.count == 1)
    }

    @Test func aReplayedAnswerIsSpokenOnce() async {
        let (model, _) = bench.signedIn()
        model.settings.speakAnswers = true
        bench.transport.on("POST", Bench.asksPath,
                           .stream(Array(Samples.askStreamLines.prefix(4)), then: .fail(URLError(.networkConnectionLost))),
                           .stream(Samples.askStreamLines))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.spoken.value == ["B"] && model.asks.first?.phase == .done)
    }

    // MARK: A 401 on an ask

    @Test func anAskRefusedByARelayThatIsCatchingUpKeepsItsKey() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"), .stream(Samples.askStreamLines))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && Set(asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
        #expect(model.asks.first?.phase == .done && model.notice == nil && model.route == .tabs)
    }

    @Test func anAskRefusedTwiceWithAGoodTokenFailsAndKeepsTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.sent("GET", "/v1/me").count == 1)
        #expect(model.notice == .stillRefused && model.route == .tabs && bench.secrets.all.count == 1 && !model.isAsking)
        #expect(model.asks.first?.phase == .failed(Notice.stillRefused.text))
    }

    @Test func anAskRefusedForGoodSignsThePhoneOut() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .status(401, detail: "missing or invalid token"))
        let fired = watchRoute(model)
        await asked(model).value
        #expect(fired.isSet && model.route == .signIn && bench.secrets.all.isEmpty && !model.isAsking)
        #expect(model.notice == .signedOut(relay: "Studio") && asksSent.count == 1)
    }

    @Test func anAskRefusedWhileTheAccountServiceIsDownKeepsTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .status(502, detail: "the Python relay does not answer"))
        await asked(model).value
        model.pause()
        #expect(model.route == .tabs && bench.secrets.all.count == 1 && model.notice == .signInUnconfirmed && asksSent.count == 1)
        #expect(model.asks.first?.phase == .failed(Notice.signInUnconfirmed.text) && !model.isAsking)
    }

    // MARK: Subject and instruction

    @Test func committingTheSameSubjectCostsNoSessionAndANewOneCostsExactlyOne() async {
        let model = answering()
        model.setSubject("histoire")
        await model.prepare()
        model.pause()
        #expect(bench.sent("POST", "/v1/sessions").count == 1)

        model.setSubject("  histoire ")  // what `.onSubmit` and `.onDisappear` both commit
        model.setSubject("histoire")
        await asked(model).value
        #expect(bench.sent("POST", "/v1/sessions").count == 1)

        model.setSubject("géographie")
        #expect(bench.sent("POST", "/v1/sessions").count == 1)  // nothing is sent by the commit itself
        await asked(model).value
        await asked(model).value
        let created = bench.sent("POST", "/v1/sessions")
        #expect(created.count == 2 && created.last?.jsonBody?["subject"] == "géographie")
        #expect(bench.model().settings.subject == "géographie")
    }

    @Test func theLLMScreenSaysWhenNothingOnItChangesTheAnswers() async {
        let (model, _) = bench.signedIn()
        #expect(model.llmNote == nil && model.usesSubjectAndInstruction)
        await model.prepare()
        model.pause()
        #expect(model.llmNote?.hasPrefix("This relay runs the built-in demo model.") == true)
        model.provider = "anthropic"
        model.relays[0].kind = "ipad"
        #expect(model.llmNote == "The iPad relay does not use the subject or the instruction." && !model.usesSubjectAndInstruction)
        #expect(model.sendLabel == "Send to iPad")
    }

    @Test func aNewSessionEndsTheOldOneAndStartsEmpty() async {
        let model = answering()
        await asked(model).value
        await model.newSession().value
        model.pause()
        for _ in 0..<2000 where bench.sent("POST", "/v1/sessions/\(Bench.sessionID)/end").isEmpty { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(bench.sent("POST", "/v1/sessions/\(Bench.sessionID)/end").count == 1)
        #expect(model.asks.isEmpty && bench.sent("POST", "/v1/sessions").count == 2)
    }
}
