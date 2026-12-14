//  AskItem.swift — one ask as shown on screen, how the relay's events change it, and the note
//  that tells the model how to answer.

import Foundation

/// One ask (one Send), as shown on screen.
struct AskItem: Identifiable, Equatable, Sendable {
    /// How far the ask has come.
    enum Phase: Equatable, Sendable {
        case waiting  // no answer yet
        case answered  // answer shown, `done` still to come: the review, then the relay stores the photos
        case done
        case failed(String)
    }

    /// What the app model must do besides showing the item.
    struct Effect: Equatable, Sendable {
        var freesSlot = false  // the next ask may start: the answer is out, or the ask is over
        var speak: String?  // the first answer, for "Speak answers"
    }

    let id: UUID  // also the Idempotency-Key
    var startedAt: Date  // the tap, or the moment a question that waited in line went out: for the countdown
    let deadline: Int
    var jpegs: [Data]  // kept as long as they may have to be sent again
    let prepMs: Int
    var phase: Phase = .waiting
    var answers: [QuickAnswer] = []
    var questions: [Question] = []
    var issues: [String] = []
    var timedOut = false
    var late = false
    var clientMs: Int?  // tap → answer on this phone
    var ttfaMs: Int?  // relay: request in → answer
    var model: String?
    var note: String?  // from the settings at the tap: the language and the custom instruction
    var words = ""  // typed for the model on the last Try again, and what its field shows on the next
    var isResending = false  // the photos of an answered ask are on their way again

    /// What the card says when `photosMissing`.
    static let photosMissingText = "Photo store failed to respond."

    /// Whether the answer is here and the relay could not store the photos: they can be sent again, or dropped.
    var photosMissing: Bool {
        phase == .done && !jpegs.isEmpty
    }

    /// What goes out in the ask's `note` field: the note, then the words typed on Try again, on a line of their own.
    var sentNote: String? {
        words.isEmpty ? note : (note ?? AskNote.task) + "\n" + words
    }

    /// Takes in one event of the ask stream.
    ///
    /// - Parameters:
    ///   - event: `AskEvent`
    ///   - elapsedMs: `Int`, milliseconds since the tap on this phone.
    /// - Returns: `Effect`, what is left for the app model to do.
    mutating func apply(_ event: AskEvent, elapsedMs: Int) -> Effect {
        var effect = Effect()
        switch event {
        case .accepted(let payload):
            model = payload.model
        case .timeout:
            timedOut = true
        case .answer(let payload):
            if answers.isEmpty {  // a replay after a network retry must not restart the clock
                clientMs = elapsedMs
                late = payload.late || elapsedMs > deadline * 1000
                effect.speak = payload.answers.map(\.answer).joined(separator: ", ")
            }
            answers = payload.answers
            ttfaMs = payload.ttfaMs
            if phase == .waiting { phase = .answered }
            effect.freesSlot = true  // the next question can be asked while the review streams
        case .review(let payload):
            questions = payload.questions
            issues = payload.issues
        case .done(let result):
            model = result.model ?? model
            if result.status == "answered" || result.status == "late" {
                phase = .done
                if result.photosStored != false { jpegs = [] }
            } else {
                issues = result.issues
                phase = .failed(result.issues.first ?? result.status)
                if result.status == "refused" { jpegs = [] }  // final: sent again, it would come back as it is
            }
            effect.freesSlot = true
        }
        return effect
    }
}

/// The `note` field of an ask. The relay puts it in place of the model's user text, so it starts
/// with that text and then says how to answer. A note that starts with "fake:" is a directive for
/// the relay's fake model: what the user typed can never be at the start.
enum AskNote {
    /// The relay's own text for an ask without a note, word for word.
    static let task = "Answer the question(s) in the photo."

    /// Writes the note of an ask.
    ///
    /// - Parameters:
    ///   - language: `ExplanationLanguage`, adds a sentence unless it is the question's own.
    ///   - instruction: `String`, the user's, put at the end.
    /// - Returns: `String?`, nil when there is nothing to add: the relay then uses its own text.
    static func compose(language: ExplanationLanguage, instruction: String) -> String? {
        var parts: [String] = []
        if let name = language.nameForTheModel { parts.append("Write the explanations in \(name).") }
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instruction.isEmpty { parts.append(instruction) }
        return parts.isEmpty ? nil : ([task] + parts).joined(separator: " ")
    }
}
