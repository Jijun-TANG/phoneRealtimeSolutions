//  RelayClient.swift — the HTTP contract of docs/BUILD_PLAN.md §6, seen from the phone.
//  DTOs mirror the JSON field for field (snake_case on the wire).

import Foundation

// MARK: - Wire types

struct RelayProfile: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var kind: String  // "mac" | "ipad" | "iphone"
    var baseURL: URL
}

struct Health: Codable, Sendable {
    let ok: Bool
    let name: String
    let kind: String
}

struct SessionInfo: Codable, Sendable {
    let sessionId: UUID
    let provider: String
    let deadlines: [Int]
    let defaultDeadlineS: Double
    let profiles: [String: String]
}

struct Choice: Codable, Hashable, Sendable {
    let label: String
    let text: String
    let keyError: String
}

struct Question: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let index: Int
    let kind: String  // "mcq" | "blank"
    let lang: String
    let questionText: String
    let choices: [Choice]
    let answer: String
    let answerText: String
    let accepted: [String]
    let explanation: String
    let confidence: Double
}

struct QuickAnswer: Codable, Hashable, Sendable {
    let index: Int
    let answer: String
    let confidence: Double
}

struct AnswerPayload: Codable, Sendable {
    let answers: [QuickAnswer]
    let ttfaMs: Int?
    let late: Bool
}

struct ReviewPayload: Codable, Sendable {
    let questions: [Question]
    let issues: [String]
}

struct AcceptedPayload: Codable, Sendable {
    let askId: UUID
    let deadlineS: Double
    let model: String?
}

/// The `done` event, and one stored ask in `GET /v1/sessions/{id}`.
struct AskResult: Codable, Sendable {
    var askId: UUID?
    var status: String  // answered | late | refused | failed
    var deadlineS: Double?
    var ttfaMs: Int?
    var totalMs: Int?
    var overheadMs: Int?
    var model: String?
    var issues: [String]
    var questions: [Question]?
}

struct History: Codable, Sendable {
    let asks: [AskResult]
}

enum AskEvent: Sendable {
    case accepted(AcceptedPayload)
    case answer(AnswerPayload)
    case timeout
    case review(ReviewPayload)
    case done(AskResult)
}

enum RelayError: LocalizedError {
    case http(Int, String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .http(let code, let detail): detail.isEmpty ? "The relay answered \(code)." : "\(detail) (\(code))"
        case .badResponse: "The relay sent something unexpected."
        }
    }
}

enum Wire {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()
}

// MARK: - Server-Sent Events

/// `URLSession.AsyncBytes.lines` drops empty lines, so this reader doesn't wait for the blank
/// line between events: every `data:` line is dispatched with the last `event:` name seen.
struct SSEParser {
    private var name = "message"

    mutating func feed(_ line: String) -> (name: String, data: String)? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil }
        defer { name = "message" }
        return (name, line.dropFirst(5).trimmingCharacters(in: .whitespaces))
    }
}

extension AskEvent {
    static func decode(name: String, data: String) -> AskEvent? {
        let json = Data(data.utf8)
        switch name {
        case "accepted": return (try? Wire.decoder.decode(AcceptedPayload.self, from: json)).map(AskEvent.accepted)
        case "answer": return (try? Wire.decoder.decode(AnswerPayload.self, from: json)).map(AskEvent.answer)
        case "timeout": return .timeout
        case "review": return (try? Wire.decoder.decode(ReviewPayload.self, from: json)).map(AskEvent.review)
        case "done": return (try? Wire.decoder.decode(AskResult.self, from: json)).map(AskEvent.done)
        default: return nil
        }
    }
}

// MARK: - Multipart

func multipartBody(boundary: String, images: [Data], fields: [String: String]) -> Data {
    var body = Data()
    func add(_ text: String) { body.append(Data(text.utf8)) }
    for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
    }
    for (index, jpeg) in images.enumerated() {
        add("--\(boundary)\r\nContent-Disposition: form-data; name=\"images\"; filename=\"page\(index + 1).jpg\"\r\n")
        add("Content-Type: image/jpeg\r\n\r\n")
        body.append(jpeg)
        add("\r\n")
    }
    add("--\(boundary)--\r\n")
    return body
}

// MARK: - Client

struct RelayClient: Sendable {
    let baseURL: URL
    let token: String

    /// One shared session: connections to the relay stay open between asks.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private func request(_ method: String, _ path: String, json: Data? = nil) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let json {
            request.httpBody = json
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        guard (200..<300).contains(http.statusCode) else { throw RelayError.http(http.statusCode, Self.detail(data)) }
        return data
    }

    private static func detail(_ data: Data) -> String {
        struct Detail: Decodable { let detail: String }
        return (try? JSONDecoder().decode(Detail.self, from: data))?.detail ?? ""
    }

    /// Round-trip time in milliseconds, and who answered. No token needed.
    func health() async throws -> (health: Health, ms: Int) {
        let start = ContinuousClock.now
        var request = URLRequest(url: baseURL.appending(path: "healthz"))
        request.timeoutInterval = 4
        let data = try await send(request)
        let elapsed = ContinuousClock.now - start
        return (try Wire.decoder.decode(Health.self, from: data), Int(elapsed / .milliseconds(1)))
    }

    /// Keeps phone → relay and relay → provider connections open. Failures don't matter.
    func warm() async {
        _ = try? await send(request("POST", "v1/warm"))
    }

    func createSession(deviceLabel: String, subject: String?, locale: String) async throws -> SessionInfo {
        struct Body: Encodable { let deviceLabel: String; let subject: String?; let locale: String }
        let body = try Wire.encoder.encode(Body(deviceLabel: deviceLabel, subject: subject, locale: locale))
        return try Wire.decoder.decode(SessionInfo.self, from: try await send(request("POST", "v1/sessions", json: body)))
    }

    func history(sessionID: UUID) async throws -> [AskResult] {
        let data = try await send(request("GET", "v1/sessions/\(sessionID.uuidString.lowercased())"))
        return try Wire.decoder.decode(History.self, from: data).asks
    }

    func endSession(_ sessionID: UUID) async {
        _ = try? await send(request("POST", "v1/sessions/\(sessionID.uuidString.lowercased())/end"))
    }

    /// One ask as a stream of events. Network errors are retried with the same key, so the relay
    /// joins the running ask or replays the stored one: never a second model call.
    func ask(sessionID: UUID, jpegs: [Data], deadline: Int, key: UUID, prepMs: Int) -> AsyncThrowingStream<AskEvent, Error> {
        let boundary = "AskRelay-\(UUID().uuidString)"
        var request = request("POST", "v1/sessions/\(sessionID.uuidString.lowercased())/asks")
        request.timeoutInterval = TimeInterval(deadline) + 45  // deadline + the relay's grace + margin
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(key.uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")
        request.setValue(String(prepMs), forHTTPHeaderField: "X-Client-Prep-Ms")
        request.httpBody = multipartBody(boundary: boundary, images: jpegs, fields: ["deadline_s": String(deadline)])
        let prepared = request

        return AsyncThrowingStream { continuation in
            let task = Task {
                var attempt = 0
                while true {
                    attempt += 1
                    do {
                        let (bytes, response) = try await Self.session.bytes(for: prepared)
                        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
                        guard http.statusCode == 200 else {
                            var data = Data()
                            for try await byte in bytes { data.append(byte) }
                            throw RelayError.http(http.statusCode, Self.detail(data))
                        }
                        var parser = SSEParser()
                        var finished = false
                        for try await line in bytes.lines {
                            guard let (name, data) = parser.feed(line),
                                  let event = AskEvent.decode(name: name, data: data) else { continue }
                            continuation.yield(event)
                            if case .done = event { finished = true }
                        }
                        if finished {
                            continuation.finish()
                            return
                        }
                        throw URLError(.networkConnectionLost)  // the stream ended before `done`
                    } catch let error as URLError where attempt < 3 && error.code != .cancelled {
                        try? await Task.sleep(for: .milliseconds(attempt == 1 ? 400 : 1500))
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
