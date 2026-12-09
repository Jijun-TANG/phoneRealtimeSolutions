//  AskItemTests.swift — how the events of the ask stream change the ask on screen, and the note
//  that tells the model how to answer.

import Foundation
import Testing
@testable import AskRelay

struct AskItemTests {
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])

    private func item(deadline: Int = 10) -> AskItem {
        AskItem(id: UUID(), startedAt: Date(), deadline: deadline, jpegs: [jpeg], prepMs: 40)
    }

    private func answer(_ answers: [String] = ["B"], ttfaMs: Int? = 2900, late: Bool = false) -> AskEvent {
        .answer(AnswerPayload(answers: answers.enumerated().map { QuickAnswer(index: $0.offset + 1, answer: $0.element, confidence: 0.9) },
                              ttfaMs: ttfaMs, late: late))
    }

    private func done(_ status: String, model: String? = "claude-opus-5-5", issues: [String] = []) -> AskEvent {
        .done(AskResult(askId: UUID(), status: status, deadlineS: 10, ttfaMs: 2900, totalMs: 5200, overheadMs: 3, model: model,
                        issues: issues, questions: nil))
    }

    @Test func aNewItemWaits() {
        let item = item()
        #expect(item.phase == .waiting && item.answers.isEmpty && item.questions.isEmpty && item.issues.isEmpty)
        #expect(!item.timedOut && !item.late && item.clientMs == nil && item.ttfaMs == nil && item.model == nil && item.note == nil)
    }

    @Test func acceptedNamesTheModel() {
        var item = item()
        let effect = item.apply(.accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
        #expect(item.model == "claude-opus-5-5" && item.phase == .waiting)
        #expect(effect == AskItem.Effect())  // the slot stays taken, nothing is spoken
    }

    @Test func theFirstAnswerStopsTheClockAndFreesTheSlot() {
        var item = item()
        let effect = item.apply(answer(["B", "Canberra"]), elapsedMs: 3200)
        #expect(item.phase == .answered && item.answers.map(\.answer) == ["B", "Canberra"])
        #expect(item.clientMs == 3200 && item.ttfaMs == 2900 && !item.late)
        #expect(effect == AskItem.Effect(freesSlot: true, speak: "B, Canberra"))
        #expect(item.jpegs == [jpeg])  // kept until the ask is over, for a retry
    }

    @Test func anAnswerPastTheDeadlineIsLate() {
        var onTime = item(deadline: 10), past = item(deadline: 10), saidLate = item(deadline: 10)
        _ = onTime.apply(answer(), elapsedMs: 10_000)
        _ = past.apply(answer(), elapsedMs: 10_001)  // on time for the relay, late on this phone
        _ = saidLate.apply(answer(late: true), elapsedMs: 4_000)  // the relay's word is enough
        #expect(!onTime.late && past.late && saidLate.late)
    }

    @Test func aReplayedAnswerDoesNotRestartTheClock() {
        // The connection dropped after the answer; the retry replays the stream from the start.
        var item = item(deadline: 10)
        _ = item.apply(answer(["B"], ttfaMs: 2900), elapsedMs: 3200)
        let replay = item.apply(answer(["B"], ttfaMs: 2950), elapsedMs: 14_000)
        #expect(item.clientMs == 3200 && !item.late)  // still the first time, still on time
        #expect(item.ttfaMs == 2950 && item.phase == .answered)
        #expect(replay == AskItem.Effect(freesSlot: true, speak: nil))  // and not spoken twice
    }

    @Test func aTimeoutIsRememberedAndNothingElseChanges() {
        var item = item()
        let effect = item.apply(.timeout, elapsedMs: 10_050)
        #expect(item.timedOut && item.phase == .waiting && effect == AskItem.Effect())
        _ = item.apply(answer(), elapsedMs: 12_000)  // the answer still comes, late
        #expect(item.phase == .answered && item.late && item.timedOut)
    }

    @Test func theReviewFillsTheQuestions() throws {
        var item = item()
        _ = item.apply(answer(), elapsedMs: 3000)
        let review = try Wire.decoder.decode(SessionDetail.self, from: Data(Samples.sessionDetailRust.utf8))
        let questions = try #require(review.asks.first?.questions)
        let effect = item.apply(.review(ReviewPayload(questions: questions, issues: ["Page 2 is blurred."])), elapsedMs: 5000)
        #expect(item.questions == questions && item.issues == ["Page 2 is blurred."])
        #expect(item.phase == .answered && effect == AskItem.Effect())
    }

    @Test func doneEndsAnAnsweredAskAndDropsItsPhotos() {
        for status in ["answered", "late"] {
            var item = item()
            _ = item.apply(.accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
            _ = item.apply(answer(), elapsedMs: 3000)
            let effect = item.apply(done(status, model: "claude-sonnet-5"), elapsedMs: 5300)
            #expect(item.phase == .done && item.jpegs.isEmpty)
            #expect(item.model == "claude-sonnet-5")  // the model that really answered (a fallback changes it)
            #expect(effect == AskItem.Effect(freesSlot: true, speak: nil))
        }
    }

    @Test func doneWithoutAModelKeepsTheOneAcceptedNamed() {
        var item = item()
        _ = item.apply(.accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
        _ = item.apply(done("answered", model: nil), elapsedMs: 5300)
        #expect(item.model == "claude-opus-5-5")
    }

    @Test func doneFailedSaysWhyAndKeepsThePhotosForARetry() {
        var failed = item()
        let effect = failed.apply(done("failed", issues: ["The model timed out.", "second"]), elapsedMs: 61_000)
        #expect(failed.phase == .failed("The model timed out.") && failed.issues == ["The model timed out.", "second"])
        #expect(failed.jpegs == [jpeg] && effect.freesSlot && effect.speak == nil)

        var refused = item()
        _ = refused.apply(done("refused"), elapsedMs: 900)
        #expect(refused.phase == .failed("refused"))  // no issue given: the status is the reason
    }

    @Test func theCapturedStreamEndsInADoneItem() throws {
        var item = item()
        var parser = SSEParser()
        var freed = 0
        var spoken: [String] = []
        for line in Samples.askStreamLines {
            guard let (name, data) = parser.feed(line), let event = AskEvent.decode(name: name, data: data) else { continue }
            let effect = item.apply(event, elapsedMs: 150)
            if effect.freesSlot { freed += 1 }
            if let text = effect.speak { spoken.append(text) }
        }
        #expect(item.phase == .done && item.jpegs.isEmpty && item.model == "fake")
        #expect(item.answers.map(\.answer) == ["B"] && item.questions.first?.answerText == "Canberra" && item.issues.isEmpty)
        #expect(item.clientMs == 150 && !item.late && !item.timedOut)
        #expect(freed == 2 && spoken == ["B"])  // at the answer and at the end; spoken once
    }

    @Test func itemsCompareByWhatIsShown() {
        let id = UUID(), started = Date(timeIntervalSince1970: 1_800_000_000)
        var one = AskItem(id: id, startedAt: started, deadline: 10, jpegs: [jpeg], prepMs: 40, note: "Answer the question(s) in the photo. Be brief.")
        let two = one
        #expect(one == two && one.note == "Answer the question(s) in the photo. Be brief.")
        _ = one.apply(.timeout, elapsedMs: 10_000)
        #expect(one != two)
    }
}

struct AskNoteTests {
    @Test func nothingToAddIsNoNote() {
        // The relay then uses its own text.
        #expect(AskNote.compose(language: .question, instruction: "") == nil)
        #expect(AskNote.compose(language: .question, instruction: "  \n\t ") == nil)
    }

    @Test func theNoteStartsWithTheTaskThenTheLanguageThenTheInstruction() {
        #expect(AskNote.task == "Answer the question(s) in the photo.")  // the relays' own user text, which the note replaces
        #expect(AskNote.compose(language: .french, instruction: "")
            == "Answer the question(s) in the photo. Write the explanations in French.")
        #expect(AskNote.compose(language: .english, instruction: "")
            == "Answer the question(s) in the photo. Write the explanations in English.")
        #expect(AskNote.compose(language: .question, instruction: " Answer in one word. \n")
            == "Answer the question(s) in the photo. Answer in one word.")
        #expect(AskNote.compose(language: .french, instruction: "Ce sont des questions de culture générale.")
            == "Answer the question(s) in the photo. Write the explanations in French. Ce sont des questions de culture générale.")
    }

    @Test func whatTheUserTypedIsNeverAFakeModelDirective() {
        // The relay reads a note that starts with "fake:" as a directive for its test model.
        for language in ExplanationLanguage.allCases {
            for typed in ["fake:ttfa=9", "  fake:ttfa=9,review=9", "fake:", "FAKE:x"] {
                let note = AskNote.compose(language: language, instruction: typed)
                #expect(note?.hasPrefix(AskNote.task + " ") == true)
                #expect(note?.hasPrefix("fake:") == false)
            }
        }
    }

    @Test func theLanguagesAreNamedForTheModel() {
        #expect(ExplanationLanguage.allCases == [.question, .english, .french])
        #expect(ExplanationLanguage.allCases.map(\.nameForTheModel) == [nil, "English", "French"])
        #expect(ExplanationLanguage.allCases.map(\.rawValue) == ["question", "en", "fr"])  // what Settings stores
    }
}
