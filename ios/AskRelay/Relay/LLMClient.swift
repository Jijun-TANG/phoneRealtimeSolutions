//  LLMClient.swift — Relay mode's model calls, straight to the provider over HTTPS.
//  Same prompt and schema as the Mac relays (the folder shared/), same default deadline profiles as
//  relay-py/app/config.py. The reply is read in LLMReply.swift.
//  Swift has no official Anthropic SDK, so this is the Messages API over URLSession.

import Foundation

/// Who answers and how it is asked: what the screen of Relay mode sets.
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

    /// Reads a file that was built into the app.
    ///
    /// - Parameters:
    ///   - name: `String`.
    ///   - ext: `String`, its extension.
    /// - Returns: `String`, without the space around it, empty when the file is missing.
    private static func text(_ name: String, _ ext: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext),
            let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Which model and effort answers a deadline. Mirrors the defaults of relay-py/app/config.py.
struct DeadlineProfile: Equatable, Sendable {
    var model: String
    var effort: String?  // nil: send none. "off": thinking disabled.

    /// As the Mac relays write a profile: `claude-opus-5-5@low`.
    var text: String { model + (effort.map { "@\($0)" } ?? "") }

    /// Chooses the model and the effort for a deadline.
    ///
    /// Claude's effort grows with the time there is, also when one model is set for every deadline. A model of another
    /// provider gets none.
    ///
    /// - Parameters:
    ///   - deadline: `Int`, in seconds.
    ///   - settings: `LLMSettings`.
    /// - Returns: `DeadlineProfile`.
    static func resolve(deadline: Int, settings: LLMSettings) -> DeadlineProfile {
        let tier = [5, 10, 30, 60].first { $0 >= deadline } ?? 60
        switch settings.provider {
        case "fake":
            return DeadlineProfile(model: "fake")
        case "anthropic":
            let efforts = [5: "low", 10: "low", 30: "medium", 60: "high"]
            if !settings.model.isEmpty { return DeadlineProfile(model: settings.model, effort: efforts[tier]) }
            // Opus 5.5 always thinks first. For 5 s, Haiku 5.5 with thinking off is the fastest Claude option.
            return tier == 5
                ? DeadlineProfile(model: "claude-haiku-5-5", effort: "off")
                : DeadlineProfile(model: "claude-opus-5-5", effort: efforts[tier])
        default:
            return DeadlineProfile(model: settings.model)
        }
    }
}

/// How a model call ended, with the questions when there are some.
struct LLMFinal: Sendable {
    var status: String  // ok | refused | error | timeout
    var model: String
    var questions: [Question] = []
    var issues: [String] = []
    var error: String?
}

/// What a model call says while it runs.
enum LLMEvent: Sendable {
    case answers([QuickAnswer])  // as soon as the model has written them
    case final(LLMFinal)
}

/// Sends an ask to the chosen provider, as a single turn: nothing of an earlier ask goes with it.
struct LLMClient: Sendable {
    let settings: LLMSettings
    let apiKey: String

    /// Asks the model and passes its answers on before the reviews are written. Ending the stream ends the call.
    ///
    /// - Parameters:
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - deadline: `Int`, in seconds. It chooses the profile; the caller keeps the clock.
    ///   - note: `String?`, as the phone sent it (see `userText`). The demo model takes none.
    /// - Returns: `AsyncThrowingStream<LLMEvent, Error>`, `.answers` once when they are found early, then `.final`. It
    ///   throws when no request can be made, and when the connection fails or breaks.
    func stream(images: [Data], deadline: Int, note: String?) -> AsyncThrowingStream<LLMEvent, Error> {
        let profile = DeadlineProfile.resolve(deadline: deadline, settings: settings)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    switch settings.provider {
                    case "fake":
                        try await fake(continuation)
                    case "anthropic":
                        try await consume(
                            try anthropicRequest(images: images, profile: profile, note: note), anthropic: true,
                            profile: profile, into: continuation)
                    default:
                        try await consume(
                            try openAIRequest(images: images, profile: profile, note: note), anthropic: false,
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

    /// Chooses what the model reads beside the photos: the note in place of the relay's own sentence, as on the Mac
    /// relays.
    ///
    /// - Parameter note: `String?`, empty counts as none.
    /// - Returns: `String`.
    private static func userText(_ note: String?) -> String {
        note.flatMap { $0.isEmpty ? nil : $0 } ?? AskNote.task
    }

    /// Says whether a Claude model has server-side fallbacks: the API then has another model answer what this one
    /// declines.
    ///
    /// - Parameter model: `String`, its id.
    /// - Returns: `Bool`.
    static func supportsFallbacks(_ model: String) -> Bool {  // Haiku 5.5 has no server-side fallback
        ["claude-opus-5", "claude-sonnet-5-5", "claude-fable-5", "claude-mythos-5"].contains { model.hasPrefix($0) }
    }

    /// Builds the Messages API body. Pure, so that tests can check its shape.
    ///
    /// Never temperature/top_p/top_k, no prefill, no budget_tokens: the current models refuse them.
    ///
    /// - Parameters:
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - profile: `DeadlineProfile`.
    ///   - note: `String?`, see `userText`.
    /// - Returns: `[String: Any]`.
    func anthropicBody(images: [Data], profile: DeadlineProfile, note: String?) -> [String: Any] {
        var content: [[String: Any]] = images.map {
            [
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": $0.base64EncodedString()],
            ]
        }
        content.append(["type": "text", "text": Self.userText(note)])
        var outputConfig: [String: Any] = [
            "effort": profile.effort == nil || profile.effort == "off" ? "low" : profile.effort!
        ]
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

    /// Builds the request to Claude. The fallbacks are a beta, which the address and a header both name.
    ///
    /// - Parameters:
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - profile: `DeadlineProfile`.
    ///   - note: `String?`, see `userText`.
    /// - Returns: `URLRequest`.
    /// - Throws: what `JSONSerialization` throws when the body cannot be written.
    private func anthropicRequest(images: [Data], profile: DeadlineProfile, note: String?) throws -> URLRequest {
        let fallbacks = Self.supportsFallbacks(profile.model)
        var request = URLRequest(
            url: URL(string: "https://api.anthropic.com/v1/messages" + (fallbacks ? "?beta=true" : ""))!)
        request.httpMethod = "POST"
        request.timeoutInterval = 100
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if fallbacks { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(
            withJSONObject: anthropicBody(images: images, profile: profile, note: note))
        return request
    }

    /// Builds a chat completions request, for OpenAI and every server that speaks like it.
    ///
    /// - Parameters:
    ///   - images: `[Data]`, JPEGs, first page first.
    ///   - profile: `DeadlineProfile`, of which only the model is sent.
    ///   - note: `String?`, see `userText`.
    /// - Returns: `URLRequest`, without an Authorization header when no key is set: a local agent needs none.
    /// - Throws: `RelayError.badResponse` when the base URL set on the screen is empty or cannot be read as one.
    func openAIRequest(images: [Data], profile: DeadlineProfile, note: String?) throws -> URLRequest {
        var parts: [[String: Any]] = [["type": "text", "text": Self.userText(note)]]
        for jpeg in images {
            parts.append([
                "type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()],
            ])
        }
        var system = Shared.systemPrompt
        var body: [String: Any] = ["model": profile.model, "stream": true]
        if settings.useSchema, let schema = try? JSONSerialization.jsonObject(with: Data(Shared.schemaJSON.utf8)) {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": ["name": "quiz_answers", "schema": schema, "strict": true],
            ]
        } else {
            system += "\nThe JSON must match this schema exactly:\n" + Shared.schemaJSON
        }
        body["messages"] = [["role": "system", "content": system], ["role": "user", "content": parts]]
        guard let base = URL(string: settings.baseURL.trimmingCharacters(in: .whitespaces)) else {
            throw RelayError.badResponse
        }
        var request = URLRequest(url: base.appending(path: "chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 100
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    // MARK: Streaming

    /// Sends a request and reads the reply while it streams: the answers as soon as their array closes, the reviews at
    /// the end.
    ///
    /// Whatever the provider says, a refusal or an error too, ends in one `.final`.
    ///
    /// - Parameters:
    ///   - request: `URLRequest`.
    ///   - anthropic: `Bool`, true for the events of the Messages API, false for OpenAI's chunks.
    ///   - profile: `DeadlineProfile`, whose model is reported until the reply names its own.
    ///   - continuation: `AsyncThrowingStream<LLMEvent, Error>.Continuation`, gets the events.
    /// - Throws: `URLError` when the connection fails or breaks, `RelayError.badResponse` when the reply is not HTTP.
    private func consume(
        _ request: URLRequest, anthropic: Bool, profile: DeadlineProfile,
        into continuation: AsyncThrowingStream<LLMEvent, Error>.Continuation
    ) async throws {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        guard http.statusCode == 200 else {
            var data = Data()
            for try await byte in bytes where data.count < 2048 { data.append(byte) }
            let message = String(decoding: data, as: UTF8.self).prefix(300)
            continuation.yield(
                .final(
                    LLMFinal(
                        status: "error", model: profile.model,
                        error: "provider error \(http.statusCode): \(message)")))
            return
        }
        var buffer = ""
        var sent = false
        var model = profile.model
        var stop: String?
        var failure: String?
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
                continue
            }
            var delta: String?
            if anthropic {
                switch object["type"] as? String {
                case "message_start":
                    // Differs after a fallback.
                    model = (object["message"] as? [String: Any])?["model"] as? String ?? model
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

    /// Plays the demo model: the same question each time, without a call. The answer after 60 ms, the review 60 ms
    /// later.
    ///
    /// - Parameter continuation: `AsyncThrowingStream<LLMEvent, Error>.Continuation`, gets the events.
    /// - Throws: `CancellationError` when the ask is cut off.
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
