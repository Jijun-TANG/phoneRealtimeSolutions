//  LLMClient.swift — the model calls of Relay mode and of direct mode, straight to the provider over HTTPS.
//  Same prompt and schema as the Mac relays (the folder shared/), same default deadline profiles as
//  relay-py/app/config.py. The reply is read in LLMReply.swift.
//  Swift has no official Anthropic SDK, so this is the Messages API over URLSession.

import Foundation

/// Who answers and how it is asked: what `ModelSection` sets, in Relay mode and in direct mode.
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
    /// Swift runs this once for each of the two files, when the first ask goes to a real provider, and keeps the text
    /// as long as the app runs. Xcode copies the files of the folder `shared/` into the app, so this relay and the Mac
    /// relays work with the same words. `LLMClient.anthropicBody` and `LLMClient.openAIRequest` put them into their
    /// requests. A missing file would not stop an ask, only spoil its answer, which is why `RelayModeTests` looks for
    /// both texts in a request.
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
    ///
    /// `RelayCore.createSession` sends it to the phone, which lists it for each time limit in its LLM settings, and
    /// `RelayModeView.profileSummary` shows the same on the screen of the relay. It is only there to be read by people:
    /// the request to the model is built from `model` and `effort`.
    var text: String { model + (effort.map { "@\($0)" } ?? "") }

    /// Chooses the model and the effort for a deadline.
    ///
    /// Claude's effort grows with the time there is, also when one model is set for every deadline. A model of another
    /// provider gets none.
    ///
    /// `RelayCore.createSession` asks this for every time limit on offer, to tell the phone what answers it. When an
    /// ask comes in, `RelayCore.run` asks for the name that goes into the `accepted` event, and `LLMClient.stream` asks
    /// again for the call itself. Both use the settings the ask has started with, so the name is the right one. On the
    /// Mac `profile_for` has this place, and there the settings `PROFILE_5` to `PROFILE_60` can name other models.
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
    /// What the card says when Claude is chosen and no key was typed: no call is made then.
    static let missingKey = "No API key is set for Claude. Enter it next to the provider, then try again."
    /// What the card says when the provider answers 401: the key is not one of its own, or no longer.
    static let refusedKey = "The provider refused the API key. Check it next to the provider, then try again."

    let settings: LLMSettings
    let apiKey: String

    /// Takes the choice of the moment. `RelayCore` makes one client for each ask, and one for each warm-up.
    ///
    /// - Parameters:
    ///   - settings: `LLMSettings`.
    ///   - apiKey: `String`, as typed. It is mostly pasted: the space or line break around it, which would make the
    ///     provider refuse it, is dropped here for every call.
    init(settings: LLMSettings, apiKey: String) {
        self.settings = settings
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Opens or refreshes the connection to the provider with a free request, the list of its models.
    ///
    /// Called by `RelayCore.warm` while a phone is in answer mode. The ask that follows (`stream`) uses the same
    /// `URLSession.shared`, and with it the connection left open here. The reply is not read and a failure doesn't
    /// matter: the ask then opens its own. The demo model, and Claude without a key, have nobody to call.
    func warm() async {
        let address: String
        switch settings.provider {
        case "fake": return
        case "anthropic":
            guard !apiKey.isEmpty else { return }
            address = "https://api.anthropic.com/v1/models?limit=1"
        default: address = settings.baseURL.trimmingCharacters(in: .whitespaces) + "/models"
        }
        guard let url = URL(string: address) else { return }
        // The cache would answer in place of the provider, and open no connection.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        authorize(&request)
        _ = try? await URLSession.shared.data(for: request)
    }

    /// Adds the headers that say who pays: Claude's two, or a bearer token for a provider that wants one.
    ///
    /// Called last by the two request builders and by `warm`, so that the three can't differ.
    ///
    /// - Parameter request: `inout URLRequest`, to the provider of `settings`.
    private func authorize(_ request: inout URLRequest) {
        if settings.provider == "anthropic" {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Asks the model and passes its answers on before the reviews are written. Ending the stream ends the call.
    ///
    /// Called by `RelayCore.run`, once for each try of an ask. Claude without a key ends at once, in a `.final` that says
    /// so: its refusal of an empty key would take a photo's upload to arrive.
    ///
    /// `RelayCore.run` calls this once the `accepted` event is on its way to the phone, and reads what comes back in a
    /// task of its own. The call returns at once, and a second task does the work: it builds the request and gives it
    /// to `consume`, or plays the demo model with `fake`. When the hard limit in `RelayCore.run` cuts the reader off,
    /// the stream ends, the second task is cancelled, and the connection to the provider closes with it. `run_ask` in
    /// the Rust relay starts `stream_answer` at the same point.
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
                    case "anthropic" where apiKey.isEmpty:
                        continuation.yield(
                            .final(LLMFinal(status: "error", model: profile.model, error: Self.missingKey)))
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
    /// `anthropicBody` and `openAIRequest` both ask this, so a note means the same to every provider. The note was
    /// written on the phone: `AskNote.compose` puts the language and the user's instruction into it, and
    /// `AskItem.sentNote` adds the words typed on Try again. `RelayCore.ask` has read it from the form and passes it on
    /// unchanged.
    ///
    /// - Parameter note: `String?`, empty counts as none.
    /// - Returns: `String`.
    private static func userText(_ note: String?) -> String {
        note.flatMap { $0.isEmpty ? nil : $0 } ?? AskNote.task
    }

    /// Says whether a Claude model has server-side fallbacks: the API then has another model answer what this one
    /// declines.
    ///
    /// One request asks this twice: `anthropicRequest` for the address and the header, `anthropicBody` for the field
    /// `fallbacks`. They belong together, so one rule decides about all of them. The Mac relays keep the same list of
    /// models in `supports_fallbacks`.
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
    /// `anthropicRequest` calls this for each ask that goes to Claude, while the clock of the ask already runs. The
    /// photos become text here, because they travel inside the JSON, and they come before the words. On the Mac
    /// `claude_body` and `anthropic_request` do this work. They also number the pages when there are several, and add
    /// the subject of the session, which this relay does not know.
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
    /// For Claude with a key, `stream` comes here in its task and passes the result straight on to `consume`. Nothing
    /// has been sent yet, so the time it takes counts against the limit of the ask. The API key was typed on this
    /// device and reaches `RelayCore` through `RelayHost` in Relay mode, or through `DirectTransport` in direct mode,
    /// and `authorize` puts it into the request last. In Relay mode a phone never gets to see it. The time limit of the
    /// request is only a last resort, because `RelayCore.run` cuts every ask earlier.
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
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if fallbacks { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(
            withJSONObject: anthropicBody(images: images, profile: profile, note: note))
        authorize(&request)
        return request
    }

    /// Builds a chat completions request, for OpenAI and every server that speaks like it.
    ///
    /// Every provider that is neither Claude nor the demo model gets its request from here: `stream` calls it, and
    /// `consume` sends the result. The address, the model and the switch for the schema come from `ModelSection`, on
    /// the screen of Relay mode or under Direct mode in Settings, and `authorize` adds the key last, when there is one.
    /// An error here ends the stream before anything was sent, and `RelayCore.run` reports the ask as failed. On the
    /// Mac only the Python relay talks to such providers, with `openai_request`.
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
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        authorize(&request)
        return request
    }

    // MARK: Streaming

    /// Sends a request and reads the reply while it streams: the answers as soon as their array closes, the reviews at
    /// the end.
    ///
    /// Whatever the provider says, a refusal or an error too, ends in one `.final`.
    ///
    /// `stream` calls this with a finished request, in the task that feeds `RelayCore.run`. For every piece of text
    /// that arrives it asks `AnswerScanner.answers`, until the answers are complete. They go out at once, so
    /// `RelayCore.run` can send them to the phone while the model is still writing the reviews. Only when the reply has
    /// ended, and ended well, do `ReplyBuilder.parse` and `ReplyBuilder.questions` read the whole of it. Between two
    /// pieces nothing is blocked, so the calls of several asks run side by side. In the Rust relay this is `Reply.feed`
    /// for each event and `Reply.finish` at the end.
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
            let error =
                http.statusCode == 401 ? Self.refusedKey : "provider error \(http.statusCode): \(message)"
            continuation.yield(.final(LLMFinal(status: "error", model: profile.model, error: error)))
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
    /// `stream` comes here when the demo is chosen on the screen of Relay mode. No key is needed, so a phone can be
    /// tried with this relay at no cost, and several tests in `RelayServerTests` run on it. `RelayCore.run` gets the
    /// same kind of events as from `consume` and cannot tell the two apart. The fake model of the Mac relays has
    /// several questions and obeys a note such as `fake:fail`, and this one does neither.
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
