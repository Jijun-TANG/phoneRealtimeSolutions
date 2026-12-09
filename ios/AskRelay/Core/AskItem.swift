//  AskItem.swift — one ask as shown on screen, how the relay's events change it, and the note
//  that tells the model how to answer.

import Foundation

/// One ask (one Send), as shown on screen.
struct AskItem: Identifiable, Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case waiting  // no answer yet
        case answered  // answer shown, review still streaming
        case done
        case failed(String)
    }

    /// What the app model must do besides showing the item.
    struct Effect: Equatable, Sendable {
        var freesSlot = false  // the next ask may start: the answer is out, or the ask is over
        var speak: String?  // the first answer, for "Speak answers"
    }

    let id: UUID  // also the Idempotency-Key
    let startedAt: Date  // the tap, for the countdown
    let deadline: Int
    var jpegs: [Data]  // kept until the ask is done, for a retry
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
    var note: String?  // sent with the ask, and again unchanged on a retry

    /// Applies one event of the ask stream. `elapsedMs` is the time since the tap on this phone.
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
                jpegs = []
            } else {
                issues = result.issues
                phase = .failed(result.issues.first ?? result.status)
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
    static let task = "Answer the question(s) in the photo."

    /// nil when there is nothing to add: the relay then uses its own text.
    static func compose(language: ExplanationLanguage, instruction: String) -> String? {
        var parts: [String] = []
        if let name = language.nameForTheModel { parts.append("Write the explanations in \(name).") }
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instruction.isEmpty { parts.append(instruction) }
        return parts.isEmpty ? nil : ([task] + parts).joined(separator: " ")
    }
}
