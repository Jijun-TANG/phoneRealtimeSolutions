//  AskItemTests.swift — how the events of the ask stream change the ask on screen, and the note
//  that tells the model how to answer.

import Foundation
import Testing

@testable import AskRelay

/// One ask on screen, event by event: its phase, its clock, and what the model must do besides.
struct AskItemTests {
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])

    /// An ask of one photo, just started.
    ///
    /// Each test makes its own card with this and then gives it events by hand. In the app `AppModel.ask` builds the
    /// item, from the photos just taken and the settings of that moment. The four bytes are the beginning of a JPEG
    /// file; the item never reads them, it only keeps or drops them.
    ///
    /// - Parameter deadline: `Int`, the time limit in seconds.
    /// - Returns: `AskItem`.
    private func item(deadline: Int = 10) -> AskItem {
        AskItem(id: UUID(), startedAt: Date(), deadline: deadline, jpegs: [jpeg], prepMs: 40)
    }

    /// An `answer` event of the stream.
    ///
    /// On the phone `AskEvent.decode` makes this event from a line of the relay's stream. The tests build it directly,
    /// so that they can choose the words, the relay's own time, and whether the relay calls the answer late. It goes
    /// into `AskItem.apply` together with the time that the phone would have measured.
    ///
    /// - Parameters:
    ///   - answers: `[String]`, one per question, numbered from 1.
    ///   - ttfaMs: `Int?`, the relay's own time to the answer.
    ///   - late: `Bool`, what the relay says about the deadline.
    /// - Returns: `AskEvent`.
    private func answer(_ answers: [String] = ["B"], ttfaMs: Int? = 2900, late: Bool = false) -> AskEvent {
        .answer(
            AnswerPayload(
                answers: answers.enumerated().map {
                    QuickAnswer(index: $0.offset + 1, answer: $0.element, confidence: 0.9)
                },
                ttfaMs: ttfaMs, late: late))
    }

    /// The `done` event that closes a stream.
    ///
    /// A real stream always ends with this event, so a test gives it to `AskItem.apply` last. The status decides how
    /// the card ends, and `photosStored` whether it keeps its photos. The numbers are filler: the card takes its times
    /// from the `answer` event.
    ///
    /// - Parameters:
    ///   - status: `String`, how the ask ended: `answered`, `late`, `refused` or `failed`.
    ///   - model: `String?`, the model that answered.
    ///   - issues: `[String]`, what went wrong, in sentences.
    ///   - photosStored: `Bool?`, what the relay says about its photo store.
    /// - Returns: `AskEvent`.
    private func done(
        _ status: String, model: String? = "claude-opus-5-5", issues: [String] = [], photosStored: Bool? = true
    ) -> AskEvent {
        .done(
            AskResult(
                askId: UUID(), status: status, deadlineS: 10, ttfaMs: 2900, totalMs: 5200, overheadMs: 3, model: model,
                issues: issues, questions: nil, photosStored: photosStored))
    }

    /// Nothing is shown, timed or failed before the relay has said something.
    ///
    /// This is the card between the tap and the first event of the relay, and also while a question stands in line.
    /// `AskCard` shows the countdown then, or the place in line.
    @Test func aNewItemWaits() {
        let item = item()
        #expect(item.phase == .waiting && item.answers.isEmpty && item.questions.isEmpty && item.issues.isEmpty)
        #expect(
            !item.timedOut && !item.late && item.clientMs == nil && item.ttfaMs == nil && item.model == nil
                && item.note == nil)
    }

    /// `accepted` is no answer: the item goes on waiting.
    ///
    /// The relay sends `accepted` first, with the name of the model it is about to ask. `AskItem.apply` notes the name,
    /// and `AskCard` writes it in the small line under the answer later. The empty effect tells `AppModel.apply` that
    /// there is nothing to do, so the next question stays in line.
    @Test func acceptedNamesTheModel() {
        var item = item()
        let effect = item.apply(
            .accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
        #expect(item.model == "claude-opus-5-5" && item.phase == .waiting)
        #expect(effect == AskItem.Effect())  // the slot stays taken, nothing is spoken
    }

    /// Both times are kept, this phone's and the relay's, and several answers are spoken as one sentence.
    ///
    /// `AskItem.apply` changes the card itself and returns what is left to do. `AppModel.apply` then gives back the
    /// slot, the one place for a question that waits for its answer, and has the words spoken when that setting is on.
    /// The photos must still be there, because the connection can break before `done`, and then the same ask is sent
    /// again.
    @Test func theFirstAnswerStopsTheClockAndFreesTheSlot() {
        var item = item()
        let effect = item.apply(answer(["B", "Canberra"]), elapsedMs: 3200)
        #expect(item.phase == .answered && item.answers.map(\.answer) == ["B", "Canberra"])
        #expect(item.clientMs == 3200 && item.ttfaMs == 2900 && !item.late)
        #expect(effect == AskItem.Effect(freesSlot: true, speak: "B, Canberra"))
        #expect(item.jpegs == [jpeg])  // kept until the ask is over, for a retry
    }

    /// This phone's clock or the relay's word, either is enough; 10,000 ms of a 10 s limit is still in time.
    ///
    /// Three cards with the same time limit get the same answer at different moments. The two clocks can disagree: the
    /// phone counts from the tap, the relay from the moment the request came in. `AskCard` writes the word late in red,
    /// and `AnswerView` makes the phone vibrate as for an error and not as for a success.
    @Test func anAnswerPastTheDeadlineIsLate() {
        var onTime = item(deadline: 10)
        var past = item(deadline: 10)
        var saidLate = item(deadline: 10)
        _ = onTime.apply(answer(), elapsedMs: 10_000)
        _ = past.apply(answer(), elapsedMs: 10_001)  // on time for the relay, late on this phone
        _ = saidLate.apply(answer(late: true), elapsedMs: 4_000)  // the relay's word is enough
        #expect(!onTime.late && past.late && saidLate.late)
    }

    /// The connection dropped after the answer, and the retry replays the stream from the start.
    ///
    /// `RelayClient.ask` sends the same ask again by itself, and the relay says once more what it has said before. The
    /// second `answer` comes long after the limit, yet the card keeps the first time, when the user could read it. The
    /// effect frees the slot a second time, which does no harm: `AppModel.free` looks first whether the slot still
    /// belongs to this ask.
    @Test func aReplayedAnswerDoesNotRestartTheClock() {
        var item = item(deadline: 10)
        _ = item.apply(answer(["B"], ttfaMs: 2900), elapsedMs: 3200)
        let replay = item.apply(answer(["B"], ttfaMs: 2950), elapsedMs: 14_000)
        #expect(item.clientMs == 3200 && !item.late)  // still the first time, still on time
        #expect(item.ttfaMs == 2950 && item.phase == .answered)
        #expect(replay == AskItem.Effect(freesSlot: true, speak: nil))  // and not spoken twice
    }

    /// `timeout` only says that the deadline has passed: the ask still waits for its answer.
    ///
    /// On the relay a task that runs beside the model call sends this event when the time is up, and the call goes on.
    /// So the card keeps waiting and keeps the slot: the empty effect says that. Then the answer comes after all, it is
    /// shown, and it counts as late.
    @Test func aTimeoutIsRememberedAndNothingElseChanges() {
        var item = item()
        let effect = item.apply(.timeout, elapsedMs: 10_050)
        #expect(item.timedOut && item.phase == .waiting && effect == AskItem.Effect())
        _ = item.apply(answer(), elapsedMs: 12_000)  // the answer still comes, late
        #expect(item.phase == .answered && item.late && item.timedOut)
    }

    /// The review fills in under an answer already shown: same phase, nothing to speak, no slot to free.
    ///
    /// The questions come from a session that a relay once sent, so the review has its real shape. In a stream it
    /// follows the answer once the model has finished, and `AskCard` puts the questions under the answer. The card is
    /// not done yet: that comes with `done`, after the relay has dealt with the photos.
    @Test func theReviewFillsTheQuestions() throws {
        var item = item()
        _ = item.apply(answer(), elapsedMs: 3000)
        let review = try Wire.decoder.decode(SessionDetail.self, from: Data(Samples.sessionDetailRust.utf8))
        let questions = try #require(review.asks.first?.questions)
        let effect = item.apply(
            .review(ReviewPayload(questions: questions, issues: ["Page 2 is blurred."])), elapsedMs: 5000)
        #expect(item.questions == questions && item.issues == ["Page 2 is blurred."])
        #expect(item.phase == .answered && effect == AskItem.Effect())
    }

    /// `answered` and `late` are both good endings: no retry will need the photos.
    ///
    /// For each of the two endings a card first gets `accepted` and `answer`, as in a real stream. The model named in
    /// `done` takes the place of the first one, because the provider can pass a question on to another model. The slot
    /// is freed again, which changes nothing when the answer has done it already.
    @Test func doneEndsAnAnsweredAskAndDropsItsPhotos() {
        for status in ["answered", "late"] {
            var item = item()
            _ = item.apply(
                .accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
            _ = item.apply(answer(), elapsedMs: 3000)
            let effect = item.apply(done(status, model: "claude-sonnet-5"), elapsedMs: 5300)
            #expect(item.phase == .done && item.jpegs.isEmpty)
            #expect(item.model == "claude-sonnet-5")  // the model that really answered (a fallback changes it)
            #expect(effect == AskItem.Effect(freesSlot: true, speak: nil))
        }
    }

    /// Only the word `false` keeps the photos of an answered ask: a relay that says nothing has no photo store.
    ///
    /// `done` can say three things about the photos: stored, not stored, or nothing, which is how an iPad in Relay mode
    /// answers. When photos are left over, `AskItem.photosMissing` is true, and `AskCard` offers to send them again
    /// with `AppModel.resendPhotos` or to give them up with `AppModel.dropPhotos`. The sentence on that card is checked
    /// as well.
    @Test func photosTheRelayCouldNotStoreAreKept() {
        for (stored, kept) in [(true, false), (false, true), (nil, false)] as [(Bool?, Bool)] {
            var item = item()
            _ = item.apply(answer(), elapsedMs: 3000)
            #expect(!item.photosMissing)  // nothing is known before `done`
            _ = item.apply(done("answered", photosStored: stored), elapsedMs: 8300)
            #expect(item.phase == .done && item.photosMissing == kept && item.jpegs == (kept ? [jpeg] : []))
        }
        #expect(AskItem.photosMissingText == "Photo store failed to respond.")
    }

    /// A null model at the end must not blank the name already on the card.
    ///
    /// The events come without an answer in between, since only the name of the model counts here. `accepted` has
    /// written it, `done` says nothing about it, and `AskItem.apply` keeps what it has for the small line under the
    /// answer.
    @Test func doneWithoutAModelKeepsTheOneAcceptedNamed() {
        var item = item()
        _ = item.apply(
            .accepted(AcceptedPayload(askId: UUID(), deadlineS: 10, model: "claude-opus-5-5")), elapsedMs: 80)
        _ = item.apply(done("answered", model: nil), elapsedMs: 5300)
        #expect(item.model == "claude-opus-5-5")
    }

    /// The first issue is the reason shown, and without one the status is.
    ///
    /// Two cards end badly here. The one that failed keeps its photos, and `AppModel.retry` can send the same ask
    /// again. The one that was refused drops them, and without photos `AskCard` shows no Try again. The slot is freed,
    /// so nobody in line waits for an answer that will not come.
    @Test func doneFailedSaysWhyAndKeepsThePhotosForARetry() {
        var failed = item()
        let effect = failed.apply(done("failed", issues: ["The model timed out.", "second"]), elapsedMs: 61_000)
        #expect(failed.phase == .failed("The model timed out.") && failed.issues == ["The model timed out.", "second"])
        #expect(failed.jpegs == [jpeg] && effect.freesSlot && effect.speak == nil)

        var refused = item()
        _ = refused.apply(done("refused"), elapsedMs: 900)
        #expect(refused.phase == .failed("refused"))  // no issue given: the status is the reason
        #expect(refused.jpegs.isEmpty)  // the relay keeps a refusal: there is nothing to try again
    }

    /// What a relay really sent, from its lines to the card: parser, events and item together.
    ///
    /// The test does by hand what `RelayClient.ask` and `AppModel.apply` do on the phone: every line goes to
    /// `SSEParser.feed`, every event to `AskItem.apply`. It counts the effects instead of acting on them. The slot is
    /// freed at the answer and again at the end, but the words to speak come only once.
    @Test func theCapturedStreamEndsInADoneItem() throws {
        var item = item()
        var parser = SSEParser()
        var freed = 0
        var spoken: [String] = []
        for line in Samples.askStreamLines {
            guard let (name, data) = parser.feed(line), let event = AskEvent.decode(name: name, data: data) else {
                continue
            }
            let effect = item.apply(event, elapsedMs: 150)
            if effect.freesSlot { freed += 1 }
            if let text = effect.speak { spoken.append(text) }
        }
        #expect(item.phase == .done && item.jpegs.isEmpty && item.model == "fake")
        #expect(
            item.answers.map(\.answer) == ["B"] && item.questions.first?.answerText == "Canberra" && item.issues.isEmpty
        )
        #expect(item.clientMs == 150 && !item.late && !item.timedOut)
        #expect(freed == 2 && spoken == ["B"])  // at the answer and at the end; spoken once
    }

    /// Two copies are equal until an event reaches one of them.
    ///
    /// `AskItem` is a value, so the second constant is a copy that the event on the first one does not reach. The tests
    /// of the model rely on this comparison: those of `AppModelQueueTests` keep a card from before and prove with it
    /// that nothing on it has changed.
    @Test func itemsCompareByWhatIsShown() {
        let id = UUID()
        let started = Date(timeIntervalSince1970: 1_800_000_000)
        var one = AskItem(
            id: id, startedAt: started, deadline: 10, jpegs: [jpeg], prepMs: 40,
            note: "Answer the question(s) in the photo. Be brief.")
        let two = one
        #expect(one == two && one.note == "Answer the question(s) in the photo. Be brief.")
        _ = one.apply(.timeout, elapsedMs: 10_000)
        #expect(one != two)
    }
}

/// The `note` field of an ask: the task, the language, the user's instruction, the words typed on Try again.
struct AskNoteTests {
    /// The words come last, behind the note the ask had or, without one, behind the relay's own sentence. So they can
    /// be no directive for the fake model either. They have a line of their own: an instruction may end without a full
    /// stop. No words: the ask goes out as it was.
    ///
    /// `AppModel.run` and `AppModel.resendPhotos` read `AskItem.sentNote` at the moment the ask goes out. The test sets
    /// the note and the words by hand, as `AppModel.ask` and `AppModel.retry` would. In the middle `AskNote.compose`
    /// writes a real note, so the text is checked as the model behind the relay would read it.
    @Test func theWordsTypedOnTryAgainComeLast() {
        var item = AskItem(id: UUID(), startedAt: Date(), deadline: 10, jpegs: [], prepMs: 0)
        #expect(item.words.isEmpty && item.sentNote == nil)
        item.words = "fake:fail"
        #expect(item.sentNote == "Answer the question(s) in the photo.\nfake:fail")
        item.note = AskNote.compose(language: .french, instruction: "Be brief")
        item.words = "Only question 2."
        #expect(
            item.sentNote
                == "Answer the question(s) in the photo. Write the explanations in French. Be brief\nOnly question 2.")
        item.words = ""
        #expect(item.sentNote == item.note)
    }

    /// An instruction of spaces counts as none, and without a note the relay uses its own text.
    ///
    /// `AppSettings.note` gives the language and the instruction to `AskNote.compose`, and `RelayClient.ask` leaves the
    /// field out when it gets nil. On a phone where nobody has touched the LLM settings this is the normal case.
    @Test func nothingToAddIsNoNote() {
        #expect(AskNote.compose(language: .question, instruction: "") == nil)
        #expect(AskNote.compose(language: .question, instruction: "  \n\t ") == nil)
    }

    /// The note replaces the relays' own user text, so it opens with that very sentence.
    ///
    /// The sentence is written out in full first, because the relays have it in their own code and all of them must say
    /// the same. Then `AskNote.compose` is called with the language alone, with the instruction alone and with both.
    /// What it returns travels in the `note` field of the ask, and the relay hands it to the model.
    @Test func theNoteStartsWithTheTaskThenTheLanguageThenTheInstruction() {
        #expect(AskNote.task == "Answer the question(s) in the photo.")
        #expect(
            AskNote.compose(language: .french, instruction: "")
                == "Answer the question(s) in the photo. Write the explanations in French.")
        #expect(
            AskNote.compose(language: .english, instruction: "")
                == "Answer the question(s) in the photo. Write the explanations in English.")
        #expect(
            AskNote.compose(language: .question, instruction: " Answer in one word. \n")
                == "Answer the question(s) in the photo. Answer in one word.")
        #expect(
            AskNote.compose(language: .french, instruction: "Ce sont des questions de culture générale.")
                == "Answer the question(s) in the photo. Write the explanations in French. Ce sont des questions de culture générale."
        )
    }

    /// The relay reads a note that starts with "fake:" as a directive for its test model: our own sentence goes first.
    ///
    /// The tests of the relays use such notes to make the fake model slow or to make it fail. Somebody who types the
    /// same words as an instruction must not be able to do that, so the test tries them in every language and in
    /// several spellings. `AskNote.compose` filters nothing out: the sentence in front is the whole protection.
    @Test func whatTheUserTypedIsNeverAFakeModelDirective() {
        for language in ExplanationLanguage.allCases {
            for typed in ["fake:ttfa=9", "  fake:ttfa=9,review=9", "fake:", "FAKE:x"] {
                let note = AskNote.compose(language: language, instruction: typed)
                #expect(note?.hasPrefix(AskNote.task + " ") == true)
                #expect(note?.hasPrefix("fake:") == false)
            }
        }
    }

    /// The model reads the names in English, and the question's own language needs no name.
    ///
    /// `AskNote.compose` puts the name into its sentence, and writes no sentence when there is none. The order of
    /// `allCases` is the order of the rows in `LLMSettingsView`. The last check holds the words that `AppSettings.save`
    /// stores: with another spelling a phone would lose its choice at the next update.
    @Test func theLanguagesAreNamedForTheModel() {
        #expect(ExplanationLanguage.allCases == [.question, .english, .french])
        #expect(ExplanationLanguage.allCases.map(\.nameForTheModel) == [nil, "English", "French"])
        #expect(ExplanationLanguage.allCases.map(\.rawValue) == ["question", "en", "fr"])  // what Settings stores
    }
}
