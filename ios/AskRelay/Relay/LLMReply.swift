//  LLMReply.swift — what the model's text becomes: the answers as soon as their array closes, then the
//  questions with their reviews. The same rules as relay-py/app/llm/reply.py and relay-py/app/asks/questions.py.

import Foundation

/// Finds the answers in a reply that is still being written.
enum AnswerScanner {
    /// Reads the "answers" array as soon as it is complete in a partial JSON reply. Brackets inside a text do not
    /// count.
    ///
    /// - Parameter text: `String`, the reply so far.
    /// - Returns: `[QuickAnswer]?`, nil: not complete yet, or not readable.
    static func answers(in text: String) -> [QuickAnswer]? {
        let scalars = text.unicodeScalars
        guard let key = text.range(of: "\"answers\""),
            let open = scalars[key.upperBound...].firstIndex(of: "[")
        else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        var index = open
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if inString {
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                } else if scalar == "\"" {
                    inString = false
                }
            } else if scalar == "\"" {
                inString = true
            } else if scalar == "[" || scalar == "{" {
                depth += 1
            } else if scalar == "]" || scalar == "}" {
                depth -= 1
                if depth == 0 {
                    let json = String(scalars[open...index])
                    guard let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] else {
                        return nil
                    }
                    return ReplyBuilder.quickAnswers(array)
                }
            }
            index = scalars.index(after: index)
        }
        return nil
    }
}

/// Turns the model's JSON into the shapes of the contract. What the model left out gets a default.
enum ReplyBuilder {
    /// Finds the JSON object of a reply. Code fences or a sentence around it do no harm.
    ///
    /// - Parameter text: `String`, the whole reply.
    /// - Returns: `[String: Any]?`, nil when there is none or it is malformed.
    static func parse(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? [String: Any]
    }

    /// Numbers the answers from 1, as the `answer` event carries them.
    ///
    /// - Parameter array: `[Any]`, objects with `answer` and `confidence`, or bare texts.
    /// - Returns: `[QuickAnswer]`, one for each entry. An answer that is no text becomes an empty one.
    static func quickAnswers(_ array: [Any]) -> [QuickAnswer] {
        array.enumerated().map { index, entry in
            let object = entry as? [String: Any]
            let answer = (object?["answer"] as? String) ?? (entry as? String) ?? ""
            return QuickAnswer(
                index: index + 1, answer: answer.trimmingCharacters(in: .whitespaces),
                confidence: clamp(object?["confidence"]))
        }
    }

    /// Pairs answers[i] with reviews[i] into the Question shape of the contract.
    ///
    /// The answers decide how many questions there are: one without a review has empty texts.
    ///
    /// - Parameter reply: `[String: Any]`, the model's object.
    /// - Returns: `(questions: [Question], issues: [String])`, the issues being what the model says of the photo.
    static func questions(from reply: [String: Any]) -> (questions: [Question], issues: [String]) {
        let answers = quickAnswers(reply["answers"] as? [Any] ?? [])
        let reviews = reply["reviews"] as? [[String: Any]] ?? []
        let questions = answers.enumerated().map { index, answer in
            let review = index < reviews.count ? reviews[index] : [:]
            let choices = (review["choices"] as? [[String: Any]] ?? []).map {
                Choice(
                    label: $0["label"] as? String ?? "", text: $0["text"] as? String ?? "",
                    keyError: $0["key_error"] as? String ?? "")
            }
            let kind = review["kind"] as? String
            let lang = review["lang"] as? String
            return Question(
                id: UUID(), index: index + 1,
                kind: kind == "mcq" || kind == "blank" ? kind! : (choices.isEmpty ? "blank" : "mcq"),
                lang: lang == "fr" || lang == "en" ? lang! : "other",
                questionText: review["question_text"] as? String ?? "", choices: choices,
                answer: answer.answer, answerText: review["answer_text"] as? String ?? "",
                accepted: review["accepted"] as? [String] ?? [], explanation: review["explanation"] as? String ?? "",
                confidence: answer.confidence)
        }
        return (questions, reply["issues"] as? [String] ?? [])
    }

    /// Reads a confidence and keeps it between 0 and 1.
    ///
    /// - Parameter value: `Any?`.
    /// - Returns: `Double`, 0.5 when it is not a number.
    private static func clamp(_ value: Any?) -> Double {
        min(1, max(0, (value as? NSNumber)?.doubleValue ?? 0.5))
    }
}
