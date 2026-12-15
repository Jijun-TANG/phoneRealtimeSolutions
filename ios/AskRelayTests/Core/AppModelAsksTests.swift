//  AppModelAsksTests.swift — answer mode: the session, take photo → confirm → send, and the ask
//  stream with its retries. Several questions at once are in AppModelQueueTests.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Answer mode over a scripted relay, from opening the session to the last event of an ask.
@MainActor
struct AppModelAsksTests {
    let bench = Bench()
    let page = Data("page-1".utf8)

    /// A signed-in phone whose relay answers every ask with the captured stream.
    ///
    /// The tests that want an ask to go well begin with this instead of `Bench.signedIn`. The one scripted stream stays
    /// for every ask, so each question gets the answer "B", then its review, then `done`. No session is open yet when
    /// it returns: `AppModel.prepare` or the first ask opens it.
    ///
    /// - Returns: `AppModel`.
    private func answering() -> AppModel {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .stream(Samples.askStreamLines))
        return model
    }

    /// Every ask request the relay has received, retries included.
    ///
    /// The tests count it to see how often a question went out. From its requests they read the note, the pages and the
    /// key, the name by which the relay recognises an ask that is sent again. It is `Bench.sent` for one route, the
    /// asks of the only session the bench knows.
    private var asksSent: [URLRequest] { bench.sent("POST", Bench.asksPath) }

    /// One ask of one page, sent now.
    ///
    /// It goes straight to `AppModel.ask`, past the shutter and the look at the photo, which other tests of this suite
    /// go through. The card is on the list when it returns, while the request only goes out in the task it hands back.
    /// Most tests wait for this task; one keeps it and cancels it at the end, because its stream never closes by
    /// itself.
    ///
    /// - Parameter model: `AppModel`.
    /// - Returns: `Task<Void, Never>`, ends when the ask is over, its review included.
    private func asked(_ model: AppModel) -> Task<Void, Never> {
        model.ask(jpegs: [page], tapped: .now)
    }

    // MARK: Session

    /// The first ask must not wait for a session to be opened, and coming back to the screen opens no second one.
    ///
    /// The subject is set first, because it belongs to the session and travels with the request that opens it.
    /// `AppModel.prepare` then asks `/healthz`, opens the session and starts the warm-up loop, which `pause` stops
    /// again. On the phone `AnswerView` does the same when the Answer tab appears. The second `prepare` finds the
    /// session open, so the count of sessions stays at one.
    @Test func prepareChecksTheRelayAndOpensTheSessionBeforeTheFirstTap() async {
        let (model, _) = bench.signedIn()
        model.setSubject(" culture générale ")
        await model.prepare()
        model.pause()
        #expect(model.status.isOnline && model.provider == "fake" && model.isDemoModel)
        #expect(model.deadlines == [5, 10, 30, 60] && model.profiles["10"] == "fake")
        let created = bench.sent("POST", "/v1/sessions")
        #expect(created.count == 1 && bench.bearer(created.first) == "Bearer tok-1")
        #expect(
            created.first?.jsonBody?["subject"] == "culture générale"
                && created.first?.jsonBody?["device_label"] == "iPhone de test")

        await model.prepare()  // the session is already open
        model.pause()
        #expect(bench.sent("POST", "/v1/sessions").count == 1)
    }

    /// A warm connection saves the first ask its handshake; off screen the requests must stop.
    ///
    /// The loop that `AppModel.prepare` starts runs in a task beside the test, here with a millisecond between two
    /// calls instead of 25 seconds. The test waits until a few have arrived and then calls `pause`. That only asks the
    /// loop to stop: it ends at its next step, so the test waits for the task itself before it counts. From then on the
    /// number must stay the same.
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

    /// A status, not a banner: no session is tried and the token stays.
    ///
    /// The test uses `Bench.save` and not `signedIn`, because `/healthz` has to fail here. `AppModel.prepare` puts the
    /// failure into `status` and opens no session. The answer screen shows a line about it, and it is then the first
    /// ask that tries to open one.
    @Test func aRelayThatDoesNotAnswerIsShownOffline() async {
        let relay = bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac))
        bench.transport.on("GET", "/healthz", .failure(URLError(.cannotConnectToHost)))
        let model = bench.model()
        await model.prepare()
        model.pause()
        #expect(
            model.status == .offline && model.status.text == "offline" && bench.sent("POST", "/v1/sessions").isEmpty)
        #expect(model.route == .tabs && model.tokens[relay.id] == "tok-1" && model.notice == nil)
    }

    /// The relay would refuse every ask with it, so the stored setting is replaced, not only the one on screen.
    ///
    /// The 45 seconds are in the defaults before the model exists, so `AppModel.init` loads them like a choice of the
    /// user. `AppModel.ensureSession` compares them with the limits in the reply that opens the session and takes the
    /// relay's default instead. The second model reads the defaults once more, which proves that the new limit was
    /// stored.
    @Test func aTimeLimitTheRelayDoesNotOfferFallsBackToItsDefault() async {
        bench.defaults.set(45, forKey: "deadline")
        let (model, _) = bench.signedIn()
        await model.prepare()
        model.pause()
        #expect(model.settings.deadline == 10 && bench.model().settings.deadline == 10)
    }

    // MARK: Take photo, confirm, send

    /// The default: no request before Send, and after it the camera is free again at once.
    ///
    /// The test does what the buttons do: `AppModel.shutter`, then `photoTaken` with a page, then `sendPages`. Between
    /// the last call and the end of the ask it looks at the model. The question then holds the slot, the one place for
    /// a question that waits for its answer, while the camera already aims for the next one. At the end the page must
    /// be in the only request that was made.
    @Test func withConfirmationThePhotoWaitsForSend() async {
        let model = answering()
        #expect(model.settings.confirmBeforeSending && model.sendLabel == "Send to Mac")
        #expect(model.shutter() && model.capture.phase == .capturing)
        await model.photoTaken(page).value
        #expect(model.capture.phase == .reviewing && model.capture.pages == [page] && model.capture.shots == 1)
        #expect(asksSent.isEmpty && model.asking == nil && model.asks.isEmpty)

        let task = model.sendPages()
        #expect(
            model.asking == model.asks.first?.id && model.asks.count == 1 && model.capture.phase == .aiming
                && model.capture.pages.isEmpty)
        await task.value
        model.pause()
        #expect(asksSent.count == 1 && asksSent.first?.bodyText.contains("page-1") == true)
        #expect(model.asks.first?.phase == .done && model.asking == nil)
    }

    /// The camera is free again at once, whatever becomes of the ask.
    ///
    /// With the setting off `AppModel.photoTaken` hands back the task of the ask itself, because no Send follows. While
    /// that task is still under way the test presses the shutter again, and it must work. Then it waits for the answer
    /// to the first photo.
    @Test func withoutConfirmationThePhotoIsSentTheMomentItIsTaken() async {
        let model = answering()
        model.settings.confirmBeforeSending = false
        #expect(model.shutter())
        let task = model.photoTaken(page)
        #expect(model.asking != nil && model.capture.phase == .aiming && model.shutter())
        await task.value
        model.pause()
        #expect(asksSent.count == 1 && model.asks.first?.answers.map(\.answer) == ["B"])
    }

    /// The capture flow as the buttons drive it: what is sent is what is left, and what cannot be done says why.
    ///
    /// `CaptureFlowTests` proves the steps one by one; here they go through `AppModel`, which makes a request or a
    /// notice of what a step returns. Four pages are taken, a fifth is refused, one is taken back, and the request must
    /// hold the three that are left. Then the test plays a camera without a picture and a library photo that cannot be
    /// read. Each reason goes on the banner, and the next tap on the shutter clears it.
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

    /// One ask from end to end; its id on screen is its Idempotency-Key on the wire.
    ///
    /// `prepare` was not called, so `AppModel.ask` first opens the session and then reads the captured stream to its
    /// end. `AppModel.apply` takes each event to the card and gives the answer to the loudspeaker of the bench. The
    /// checks follow the same way: the card, the slot that is free again, the spoken words, and at last the request
    /// with its token, its key and its time limit.
    @Test func anAskShowsTheAnswerThenTheReviewAndFreesTheSlot() async throws {
        let model = answering()
        model.settings.speakAnswers = true
        model.settings.deadline = 30
        await asked(model).value
        model.pause()

        let item = try #require(model.asks.first)
        #expect(
            item.phase == .done && item.answers.map(\.answer) == ["B"] && item.questions.first?.answerText == "Canberra"
        )
        #expect(item.deadline == 30 && item.ttfaMs == 61 && item.model == "fake" && item.jpegs.isEmpty && !item.late)
        #expect(model.asking == nil && bench.spoken.value == ["B"] && model.status.isOnline)
        let request = try #require(asksSent.first)
        #expect(
            bench.bearer(request) == "Bearer tok-1"
                && request.value(forHTTPHeaderField: "Idempotency-Key") == item.id.uuidString.lowercased())
        #expect(
            request.bodyText.contains("name=\"deadline_s\"\r\n\r\n30") && !request.bodyText.contains("name=\"note\""))
    }

    /// This stream stops after `answer`: the next question need not wait for the review of this one.
    ///
    /// The first four lines of the captured stream are `accepted` and `answer`; after them the fake relay keeps the
    /// connection open. So the ask is still under way when the test looks, and yet `AppModel.free` has made room
    /// already. What happens when somebody waits in line is the subject of `AppModelQueueTests`. The cancel at the end
    /// lets go of the open stream.
    @Test func theAnswerFreesTheSlotWhileTheReviewStillStreams() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .stream(Array(Samples.askStreamLines.prefix(4)), then: .hang))
        let task = asked(model)
        #expect(model.asking == model.asks.first?.id)  // the slot is taken until the answer is out
        for _ in 0..<2000 where model.asks.first?.phase != .answered { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(model.asks.first?.phase == .answered && model.asking == nil)
        #expect(bench.spoken.value.isEmpty)  // "Speak answers" is off
        task.cancel()
    }

    /// One field for both, behind the task sentence; the item keeps it, so that a retry sends the same.
    ///
    /// Both settings are changed as the screen with the LLM settings changes them. `AppModel.ask` reads
    /// `AppSettings.note` once, when the question is asked, and puts the text on the card, from where it goes into the
    /// request. A later change of the settings therefore does not reach a question that has been asked already.
    @Test func theNoteCarriesTheLanguageAndTheInstruction() async {
        let model = answering()
        model.settings.explanationLanguage = .french
        model.setInstruction("Be brief.")
        await asked(model).value
        model.pause()
        #expect(
            asksSent.first?.bodyText.contains(
                "name=\"note\"\r\n\r\nAnswer the question(s) in the photo. Write the explanations in French. Be brief.\r\n"
            ) == true)
        #expect(
            model.asks.first?.note == "Answer the question(s) in the photo. Write the explanations in French. Be brief."
        )
    }

    /// A relay that was restarted or purged answers 404: the user's question must not be lost to it.
    ///
    /// The scripted relay refuses the first ask and answers the second. In between `AppModel.run` forgets the session
    /// and calls itself once more, and `ensureSession` opens a new one: that makes two sessions and two asks. The key
    /// is the same both times, so for the relay it is still one question.
    @Test func aSessionTheRelayForgotIsReopenedOnceAndTheSameKeyIsSent() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "POST", Bench.asksPath, .status(404, detail: "unknown session"), .stream(Samples.askStreamLines))
        await asked(model).value
        model.pause()
        #expect(bench.sent("POST", "/v1/sessions").count == 2 && asksSent.count == 2)
        #expect(Set(asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
        #expect(model.asks.first?.phase == .done && model.asking == nil)
    }

    /// A relay that refuses the new session too: the ask fails instead of going round.
    ///
    /// Only one reply is scripted for the asks, and the last one of a route stays, so every ask gets the 404.
    /// `AppModel.run` allows itself one new session for a question. At the second refusal it ends in `AppModel.fail`,
    /// which puts the relay's words on the card and makes room for the next question.
    @Test func aSessionIsReopenedOnlyOnce() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(404, detail: "unknown session"))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.sent("POST", "/v1/sessions").count == 2)
        #expect(model.asks.first?.phase == .failed("unknown session (404)") && model.asking == nil)
    }

    /// The photo stays on the phone, and the key makes it the same ask for the relay: no second model call.
    ///
    /// `RelayClient.ask` makes three attempts by itself, and the scripted network breaks every one of them.
    /// `AppModel.run` then marks the card as failed and shows the relay as offline. `AppModel.retry`, the button Try
    /// again, sends the fourth request, which is answered, and the same card ends well. After it `AppModel.run` asks
    /// `/healthz` once more, so the relay is shown as online again.
    @Test func aBrokenConnectionFailsTheAskAndRetrySendsTheSameKey() async {
        let (model, _) = bench.signedIn()
        await model.prepare()
        model.pause()
        bench.transport.on(
            "POST", Bench.asksPath, .failure(URLError(.networkConnectionLost)),
            .failure(URLError(.networkConnectionLost)), .failure(URLError(.networkConnectionLost)),
            .stream(Samples.askStreamLines))
        await asked(model).value
        // The stream's own three attempts.
        #expect(asksSent.count == 3 && model.status == .offline && model.asking == nil)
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

    /// The connection breaks after the answer, and the second stream brings it again.
    ///
    /// `RelayClient.ask` sees the broken connection and sends the same request again without a word to the model. So
    /// `AppModel.apply` gets the `answer` event twice. `AskItem.apply` gives out the words to speak only while the card
    /// has no answer yet, and the list in the bench, which stands for the loudspeaker, must hold them once.
    @Test func aReplayedAnswerIsSpokenOnce() async {
        let (model, _) = bench.signedIn()
        model.settings.speakAnswers = true
        bench.transport.on(
            "POST", Bench.asksPath,
            .stream(Array(Samples.askStreamLines.prefix(4)), then: .fail(URLError(.networkConnectionLost))),
            .stream(Samples.askStreamLines))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.spoken.value == ["B"] && model.asks.first?.phase == .done)
    }

    // MARK: A 401 on an ask

    /// `/v1/me` takes the token, so the same ask goes once more.
    ///
    /// A 401 is not believed at once: `AppModel.run` hands the token to `confirmToken`, which asks `/v1/me` with it and
    /// comes back without an error. `run` then calls itself once more for the same question, under the same key. The
    /// user notices nothing: the card is done, there is no banner, and the tabs are still there.
    @Test func anAskRefusedByARelayThatIsCatchingUpKeepsItsKey() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "POST", Bench.asksPath, .status(401, detail: "missing or invalid token"), .stream(Samples.askStreamLines))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && Set(asksSent.map { $0.value(forHTTPHeaderField: "Idempotency-Key") }).count == 1)
        #expect(model.asks.first?.phase == .done && model.notice == nil && model.route == .tabs)
    }

    /// One check and one more try; then the card and the banner say the same sentence.
    ///
    /// `/v1/me` says that the token is good, but the ask route keeps refusing it. After the second refusal
    /// `AppModel.run` does not ask `/v1/me` again: it sets the notice and fails the card with the same words. The token
    /// stays on the phone, because the route that knows the accounts has accepted it.
    @Test func anAskRefusedTwiceWithAGoodTokenFailsAndKeepsTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))
        await asked(model).value
        model.pause()
        #expect(asksSent.count == 2 && bench.sent("GET", "/v1/me").count == 1)
        #expect(
            model.notice == .stillRefused && model.route == .tabs && bench.secrets.all.count == 1 && model.asking == nil
        )
        #expect(model.asks.first?.phase == .failed(Notice.stillRefused.text))
    }

    /// `/v1/me` refuses the token as well: it is removed, and the ask is not sent again.
    ///
    /// After the first 401 `AppModel.confirmToken` asks `/v1/me` and gets a second one. It calls `endSignIn`, which
    /// removes the token, empties the list of asks and brings up the sign-in screen, all while `AppModel.run` still
    /// waits for it. When `run` goes on, its question is gone from the list, so there is no card left to fail.
    @Test func anAskRefusedForGoodSignsThePhoneOut() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .status(401, detail: "missing or invalid token"))
        let fired = watchRoute(model)
        await asked(model).value
        #expect(fired.isSet && model.route == .signIn && bench.secrets.all.isEmpty && model.asking == nil)
        #expect(model.notice == .signedOut(relay: "Studio") && asksSent.count == 1)
    }

    /// Nobody could say whether the token is good, and doubt never signs a phone out.
    ///
    /// On the Mac the Rust relay answers the asks and the Python relay answers `/v1/me`, so one of them can refuse
    /// while the other is not running. `AppModel.confirmToken` gets a 502, which says nothing about the token, and
    /// leaves it alone. `AppModel.run` then fails the card with the sentence of the banner and does not send the ask
    /// again.
    @Test func anAskRefusedWhileTheAccountServiceIsDownKeepsTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", Bench.asksPath, .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .status(502, detail: "the Python relay does not answer"))
        await asked(model).value
        model.pause()
        #expect(
            model.route == .tabs && bench.secrets.all.count == 1 && model.notice == .signInUnconfirmed
                && asksSent.count == 1)
        #expect(model.asks.first?.phase == .failed(Notice.signInUnconfirmed.text) && model.asking == nil)
    }

    // MARK: Subject and instruction

    /// The subject belongs to the session, and the text field commits it more than once.
    ///
    /// `AppModel.prepare` opens a session with the first subject. The same words, with or without spaces around them,
    /// change nothing in `AppSettings`, so that session stays in use. New words make `AppModel.setSubject` forget it,
    /// and nothing more: the next ask opens a session that carries them, and the one after that uses it too. A second
    /// model then finds the subject in the defaults.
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

    /// The demo model ignores the whole screen, an iPad or iPhone in Relay mode the subject.
    ///
    /// Before a session is open the model behind the relay is not known, so `AppModel.llmNote` stays silent.
    /// `AppModel.prepare` opens one, and the captured reply names the fake model. Then the test changes the provider
    /// and the kind of the relay by hand, to see the other sentence and the words on the Send button for each kind.
    @Test func theLLMScreenSaysWhenNothingOnItChangesTheAnswers() async {
        let (model, _) = bench.signedIn()
        #expect(model.llmNote == nil && model.usesSubject)
        await model.prepare()
        model.pause()
        #expect(model.llmNote?.hasPrefix("This relay runs the built-in demo model.") == true)
        model.provider = "anthropic"
        for (kind, label) in [("iphone", "Send to iPhone"), ("ipad", "Send to iPad")] {
            model.relays[0].kind = kind
            #expect(model.llmNote == "This relay does not use the subject." && !model.usesSubject)
            #expect(model.sendLabel == label)
        }
    }

    /// The relay is told that the old one is over, and its cards leave the screen.
    ///
    /// An ask runs first, so that there is a session to end and a card to clear. `AppModel.newSession` sends the end of
    /// the old session in a task nobody waits for, and opens the next one with `prepare` at the same time. That is why
    /// the test looks again and again until the request for the end has arrived.
    @Test func aNewSessionEndsTheOldOneAndStartsEmpty() async {
        let model = answering()
        await asked(model).value
        await model.newSession().value
        model.pause()
        for _ in 0..<2000 where bench.sent("POST", "/v1/sessions/\(Bench.sessionID)/end").isEmpty {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(bench.sent("POST", "/v1/sessions/\(Bench.sessionID)/end").count == 1)
        #expect(model.asks.isEmpty && bench.sent("POST", "/v1/sessions").count == 2)
    }
}
