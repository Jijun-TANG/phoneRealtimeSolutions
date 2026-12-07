//  LLMClient.swift — Relay mode's model calls, straight to the provider over HTTPS.
//  Same prompt, schema, deadline profiles and answers-first scanner as relay/app/llm.py.
//  Swift has no official Anthropic SDK, so this is the Messages API over URLSession.

import Foundation

struct LLMSettings: Codable, Equatable, Sendable {
    var provider = "anthropic"  // anthropic | openai | fake
    var baseURL = "https://api.openai.com/v1"  // OpenAI-compatible providers only
    var model = ""  // one model for every deadline. Empty: the Claude defaults.
    var useSchema = true  // off: the schema is described in the prompt (for local agents)
}

/// The prompt and schema shared with the Mac relay (repository folder `shared/`).
enum Shared {
    static let systemPrompt = text("system_prompt", "txt")
    static let schemaJSON = text("answer_schema", "json")

    private static func text(_ name: String, _ ext: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Which model and effort answers a deadline. Mirrors the defaults of relay/app/config.py.
struct DeadlineProfile: Equatable, Sendable {
    var model: String
    var effort: String?  // nil: send none. "off": thinking disabled.

    var text: String { model + (effort.map { "@\($0)" } ?? "") }

    static func resolve(deadline: Int, settings: LLMSettings) -> DeadlineProfile {
        let tier = [5, 10, 30, 60].first { $0 >= deadline } ?? 60
        switch settings.provider {
        case "fake":
            return DeadlineProfile(model: "fake")
        case "anthropic":
            let efforts = [5: "low", 10: "low", 30: "medium", 60: "high"]
            if !settings.model.isEmpty { return DeadlineProfile(model: settings.model, effort: efforts[tier]) }
            // Opus 5.5 always thinks first. For 5 s, Haiku 5.5 with thinking off is the fastest Claude option.
            return tier == 5 ? DeadlineProfile(model: "claude-haiku-5-5", effort: "off")
                             : DeadlineProfile(model: "claude-opus-5-5", effort: efforts[tier])
        default:
            return DeadlineProfile(model: settings.model)
        }
    }
}

enum AnswerScanner {
    /// The "answers" array as soon as it is complete in a partial JSON reply.
    static func answers(in text: String) -> [QuickAnswer]? {
        let scalars = text.unicodeScalars
        guard let key = text.range(of: "\"answers\""),
              let open = scalars[key.upperBound...].firstIndex(of: "[") else { return nil }
        var depth = 0, inString = false, escaped = false
        var index = open
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if inString {
                if escaped { escaped = false } else if scalar == "\\" { escaped = true } else if scalar == "\"" { inString = false }
            } else if scalar == "\"" {
                inString = true
            } else if scalar == "[" || scalar == "{" {
                depth += 1
            } else if scalar == "]" || scalar == "}" {
                depth -= 1
                if depth == 0 {
                    let json = String(scalars[open...index])
                    guard let array = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [Any] else { return nil }
                    return ReplyBuilder.quickAnswers(array)
                }
            }
            index = scalars.index(after: index)
        }
        return nil
    }
}

enum ReplyBuilder {
    /// The JSON object of a reply. Code fences or a sentence around it do no harm.
    static func parse(_ text: String) -> [String: Any]? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8))) as? [String: Any]
    }

    static func quickAnswers(_ array: [Any]) -> [QuickAnswer] {
        array.enumerated().map { index, entry in
            let object = entry as? [String: Any]
            let answer = (object?["answer"] as? String) ?? (entry as? String) ?? ""
            return QuickAnswer(index: index + 1, answer: answer.trimmingCharacters(in: .whitespaces),
                               confidence: clamp(object?["confidence"]))
        }
    }

    /// Pairs answers[i] with reviews[i] into the Question shape of the contract.
    static func questions(from reply: [String: Any]) -> (questions: [Question], issues: [String]) {
        let answers = quickAnswers(reply["answers"] as? [Any] ?? [])
        let reviews = reply["reviews"] as? [[String: Any]] ?? []
        let questions = answers.enumerated().map { index, answer in
            let review = index < reviews.count ? reviews[index] : [:]
            let choices = (review["choices"] as? [[String: Any]] ?? []).map {
                Choice(label: $0["label"] as? String ?? "", text: $0["text"] as? String ?? "", keyError: $0["key_error"] as? String ?? "")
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

    private static func clamp(_ value: Any?) -> Double {
        min(1, max(0, (value as? NSNumber)?.doubleValue ?? 0.5))
    }
}

struct LLMFinal: Sendable {
    var status: String  // ok | refused | error | timeout
    var model: String
    var questions: [Question] = []
    var issues: [String] = []
    var error: String?
}

enum LLMEvent: Sendable {
    case answers([QuickAnswer])  // as soon as the model has written them
    case final(LLMFinal)
}

struct LLMClient: Sendable {
    let settings: LLMSettings
    let apiKey: String

    func stream(images: [Data], deadline: Int) -> AsyncThrowingStream<LLMEvent, Error> {
        let profile = DeadlineProfile.resolve(deadline: deadline, settings: settings)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    switch settings.provider {
                    case "fake":
                        try await fake(continuation)
                    case "anthropic":
                        try await consume(try anthropicRequest(images: images, profile: profile), anthropic: true,
                                          profile: profile, into: continuation)
                    default:
                        try await consume(try openAIRequest(images: images, profile: profile), anthropic: false,
                                          profile: profile, into: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Requests

    static func supportsFallbacks(_ model: String) -> Bool {  // Haiku 5.5 has no server-side fallback
        ["claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"].contains { model.hasPrefix($0) }
    }

    /// The Messages API body. Never temperature/top_p/top_k, no prefill, no budget_tokens.
    func anthropicBody(images: [Data], profile: DeadlineProfile) -> [String: Any] {
        var content: [[String: Any]] = images.map {
            ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()]]
        }
        content.append(["type": "text", "text": "Answer the question(s) in the photo."])
        var outputConfig: [String: Any] = ["effort": profile.effort == nil || profile.effort == "off" ? "low" : profile.effort!]
        var system = Shared.systemPrompt
        if settings.useSchema, let schema = try? JSONSerialization.jsonObject(with: Data(Shared.schemaJSON.utf8)) {
            outputConfig["format"] = ["type": "json_schema", "schema": schema]
        } else {
            system += "\nThe JSON must match this schema exactly:\n" + Shared.schemaJSON
        }
        var body: [String: Any] = [
            "model": profile.model, "max_tokens": 16000, "stream": true, "system": system,
            "messages": [["role": "user", "content": content]], "output_config": outputConfig,
        ]
        if profile.effort == "off" { body["thinking"] = ["type": "disabled"] }  // Haiku 5.5 only
        if Self.supportsFallbacks(profile.model) { body["fallbacks"] = "default" }
        return body
    }

    private func anthropicRequest(images: [Data], profile: DeadlineProfile) throws -> URLRequest {
        let fallbacks = Self.supportsFallbacks(profile.model)
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages" + (fallbacks ? "?beta=true" : ""))!)
        request.httpMethod = "POST"
        request.timeoutInterval = 100
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if fallbacks { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: anthropicBody(images: images, profile: profile))
        return request
    }

    private func openAIRequest(images: [Data], profile: DeadlineProfile) throws -> URLRequest {
        var parts: [[String: Any]] = [["type": "text", "text": "Answer the question(s) in the photo."]]
        for jpeg in images {
            parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
        }
        var system = Shared.systemPrompt
        var body: [String: Any] = ["model": profile.model, "stream": true]
        if settings.useSchema, let schema = try? JSONSerialization.jsonObject(with: Data(Shared.schemaJSON.utf8)) {
            body["response_format"] = ["type": "json_schema",
                                       "json_schema": ["name": "quiz_answers", "schema": schema, "strict": true]]
        } else {
            system += "\nThe JSON must match this schema exactly:\n" + Shared.schemaJSON
        }
        body["messages"] = [["role": "system", "content": system], ["role": "user", "content": parts]]
        guard let base = URL(string: settings.baseURL.trimmingCharacters(in: .whitespaces)) else { throw RelayError.badResponse }
        var request = URLRequest(url: base.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 100
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: Streaming

    private func consume(_ request: URLRequest, anthropic: Bool, profile: DeadlineProfile,
                         into continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation) async throws {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        guard http.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes where data.count < 2048 { data.append(byte) }
            let message = String(decoding: data, as: UTF8.self).prefix(300)
            continuation.yield(.final(LLMFinal(status: "error", model: profile.model,
                                               error: "provider error \(http.statusCode): \(message)")))
            return
        }
        var buffer = "", sent = false, model = profile.model
        var stop: String?, failure: String?
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { continue }
            var delta: String?
            if anthropic {
                switch object["type"] as? String {
                case "message_start":
                    model = (object["message"] as? [String: Any])?["model"] as? String ?? model  // differs after a fallback
                case "content_block_delta":
                    if let part = object["delta"] as? [String: Any], part["type"] as? String == "text_delta" {
                        delta = part["text"] as? String
                    }
                case "message_delta":
                    stop = (object["delta"] as? [String: Any])?["stop_reason"] as? String ?? stop
                case "error":
                    failure = (object["error"] as? [String: Any])?["message"] as? String ?? "provider error"
                default:
                    break
                }
            } else {
                model = object["model"] as? String ?? model
                if let choice = (object["choices"] as? [[String: Any]])?.first {
                    delta = (choice["delta"] as? [String: Any])?["content"] as? String
                    stop = choice["finish_reason"] as? String ?? stop
                }
            }
            guard let delta else { continue }
            buffer += delta
            if !sent, let answers = AnswerScanner.answers(in: buffer) {
                sent = true
                continuation.yield(.answers(answers))
            }
        }
        var final = LLMFinal(status: "ok", model: model)
        if let failure {
            final.status = "error"
            final.error = failure
        } else if stop == "refusal" || stop == "content_filter" {  // check the stop reason before reading content
            final.status = "refused"
            final.error = "the model declined this request"
        } else if stop == "max_tokens" || stop == "length" {
            final.status = "error"
            final.error = "reply truncated"
        } else if let reply = ReplyBuilder.parse(buffer) {
            (final.questions, final.issues) = ReplyBuilder.questions(from: reply)
        } else {
            final.status = "error"
            final.error = "unparseable reply: " + buffer.prefix(200)
        }
        continuation.yield(.final(final))
    }

    private func fake(_ continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation) async throws {
        try await Task.sleep(for: .milliseconds(60))
        continuation.yield(.answers([QuickAnswer(index: 1, answer: "B", confidence: 0.9)]))
        try await Task.sleep(for: .milliseconds(60))
        let question = Question(
            id: UUID(), index: 1, kind: "mcq", lang: "fr", questionText: "Quelle est la capitale de l'Australie ?",
            choices: [
                Choice(label: "A", text: "Sydney", keyError: "plus grande ville, pas la capitale"),
                Choice(label: "B", text: "Canberra", keyError: ""),
                Choice(label: "C", text: "Melbourne", keyError: "ancienne capitale provisoire"),
                Choice(label: "D", text: "Perth", keyError: "capitale d'un État, pas du pays"),
            ],
            answer: "B", answerText: "Canberra", accepted: [],
            explanation: "Canberra est la capitale fédérale de l'Australie depuis 1913.", confidence: 0.9)
        continuation.yield(.final(LLMFinal(status: "ok", model: "fake", questions: [question])))
    }
}
