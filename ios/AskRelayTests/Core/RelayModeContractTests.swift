//  RelayModeContractTests.swift — what Relay mode needs from Core, spelled the way it spells it.
//  ios/AskRelay/Relay is compiled by Xcode only, so the expressions of RelayCore.swift,
//  LLMClient.swift, LLMReply.swift, RelayModeView.swift and RelayModeTests.swift are repeated here
//  verbatim: a change to Core that would break Relay mode stops compiling here first.

import Foundation
import Observation
import Testing

@testable import AskRelay

/// Relay mode's use of Core: that this compiles is most of the proof.
struct RelayModeContractTests {
    /// Built as RelayCore, LLMReply and LLMClient build them, sent in the contract's snake_case, read back as the
    /// phone does.
    ///
    /// The values are made in the order in which a phone would meet them: the health of the relay, a session, the
    /// events of an ask, and the history that is asked for later. `sent` writes them as `RelayCore` does. The session
    /// and the history are then read back with `Wire.decoder`, as `RelayClient` does on the phone. One thing must be
    /// missing: a relay without a photo store may not send `photos_stored`, or the phone would take it for a word about
    /// its photos.
    @Test func relayModeStillBuildsEveryWireValueTheSameWay() throws {
        let askID = UUID()
        let session = UUID()
        let deadline = 10
        let totalMs = 5200
        let ttfaMs: Int? = 2900

        // RelayCore.swift: health, a new session, the events of an ask.
        let health = Health(ok: true, name: "iPad", kind: "ipad")
        let info = SessionInfo(
            sessionId: session, provider: "anthropic", deadlines: [5, 10, 30, 60],
            defaultDeadlineS: 10, profiles: ["10": "claude-opus-5-5@low"])
        let accepted = AcceptedPayload(askId: askID, deadlineS: Double(deadline), model: "claude-opus-5-5")

        // LLMReply.swift: what the model's reply becomes.
        let quick = QuickAnswer(index: 1, answer: "B", confidence: 0.9)
        let question = Question(
            id: UUID(), index: 1, kind: "mcq", lang: "fr", questionText: "Quelle est la capitale de l'Australie ?",
            choices: [
                Choice(label: "A", text: "Sydney", keyError: "plus grande ville, pas la capitale"),
                Choice(label: "B", text: "Canberra", keyError: ""),
            ],
            answer: "B", answerText: "Canberra", accepted: [],
            explanation: "Canberra est la capitale fédérale de l'Australie depuis 1913.", confidence: 0.9)
        let questions = [question]

        // RelayCore.swift again: the answer, the review, the result and what is kept of it.
        let answers = questions.map { QuickAnswer(index: $0.index, answer: $0.answer, confidence: $0.confidence) }
        let answer = AnswerPayload(answers: answers, ttfaMs: totalMs, late: totalMs > deadline * 1000)
        let review = ReviewPayload(questions: questions, issues: [])
        var result = AskResult(
            askId: askID, status: "answered", deadlineS: Double(deadline), ttfaMs: ttfaMs, totalMs: totalMs,
            overheadMs: 3, model: "claude-opus-5-5", issues: [], questions: nil)
        result.questions = questions
        let replayed = AcceptedPayload(askId: askID, deadlineS: result.deadlineS ?? 10, model: result.model)
        let late = AnswerPayload(answers: answers, ttfaMs: result.ttfaMs, late: result.status == "late")
        /// The session of `GET /v1/sessions/{id}`: Relay mode knows its id only.
        struct SessionRef: Encodable { let id: UUID }
        /// The whole reply of that route.
        struct Body: Encodable {
            let session: SessionRef
            let asks: [AskResult]
        }
        let history = Body(session: SessionRef(id: session), asks: [result])

        /// The JSON a phone would get.
        ///
        /// It does what the private `json` of `RelayCore` does with `Wire.encoder`. Only a failure is treated
        /// differently: here it ends the test, while `RelayCore` would send an empty object. The test looks for names
        /// in the text that comes back, or gives it to `Wire.decoder`.
        ///
        /// - Parameter value: `some Encodable`.
        /// - Returns: `String`.
        /// - Throws: `EncodingError`, which fails the test.
        func sent(_ value: some Encodable) throws -> String {
            String(decoding: try Wire.encoder.encode(value), as: UTF8.self)
        }
        #expect(try sent(health).contains(#""ok":true"#))
        #expect(try Wire.decoder.decode(SessionInfo.self, from: Data(try sent(info).utf8)).sessionId == session)
        #expect(try sent(info).contains(#""default_deadline_s":10"#) && sent(accepted).contains(#""ask_id""#))
        #expect(try sent(answer).contains(#""ttfa_ms":5200"#) && sent(late).contains(#""late":false"#))
        #expect(try sent(review).contains(#""question_text""#) && sent(replayed).contains(#""deadline_s":10"#))
        #expect(
            try Wire.decoder.decode(SessionDetail.self, from: Data(try sent(history).utf8)).asks.first?.questions
                == questions)
        #expect(answers == [quick])
        #expect(try !sent(result).contains("photos_stored"))  // Relay mode has no photo store and says nothing of it

        // LLMClient.swift: what the model reads beside the photos of an ask without a note.
        let _: String = AskNote.task

        // LLMClient.swift throws it, RelayCore.swift shows it.
        let error: any Error = RelayError.badResponse
        #expect(error.localizedDescription == "The relay sent something unexpected.")

        // RelayModeTests.swift
        let body = multipartBody(
            boundary: "B", images: [Data([0xFF, 0xD8]), Data([0xFF, 0xD8])], fields: ["deadline_s": "30"])
        #expect(
            String(decoding: body, as: UTF8.self).hasPrefix(
                "--B\r\nContent-Disposition: form-data; name=\"deadline_s\"\r\n\r\n30\r\n"))
    }

    /// RelayModeView.swift: `@Bindable var model: AppModel`, and its last button, `model.role = .scanner`.
    ///
    /// An `AppModel` over the fakes is switched to Relay mode and back by setting `role`, as the buttons of the two
    /// screens do it. `route` must follow at once, because `RootView` chooses the screen by it. Each change is in the
    /// settings store immediately, so an iPad that is started again comes up as what it was.
    @MainActor @Test func relayModeViewStillBindsTheModelAndLeavesRelayMode() {
        /// Compiles for what `@Bindable` accepts.
        ///
        /// There is nothing in its body: the compiler checks the demand on the type, and at run time nothing happens.
        /// `RelayModeView` declares its model with `@Bindable`, so `AppModel` has to stay a class that SwiftUI can
        /// observe. For the other screens `ViewContractTests` has a helper of the same kind.
        ///
        /// - Parameter _: `Model.Type`, the app model.
        func bindable<Model: AnyObject & Observable>(_: Model.Type) {}
        bindable(AppModel.self)

        let scratch = ScratchDefaults()
        let model = AppModel(
            environment: AppEnvironment(
                transport: FakeTransport(), secrets: MemorySecrets(), defaults: scratch.defaults,
                deviceLabel: "iPad", speak: { _ in }))
        model.role = .relay
        #expect(model.route == .relayMode && StoredState.role(in: scratch.defaults) == .relay)
        model.role = .scanner
        #expect(model.route == .welcome && scratch.defaults.string(forKey: "role") == "scanner")
    }
}
