//  Wire.swift — the ask contract of docs/BUILD_PLAN.md §6, shared by the phone and by Relay mode.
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

/// The `done` event, and one ask as Relay mode stores it.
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

enum AskEvent: Sendable {
    case accepted(AcceptedPayload)
    case answer(AnswerPayload)
    case timeout
    case review(ReviewPayload)
    case done(AskResult)
}

enum RelayError: LocalizedError, Equatable {
    case http(Int, String)
    case badResponse
    /// A refusal that names itself: the `{"detail", "code"}` body of the account routes, and the
    /// seconds of `Retry-After` when the relay sent them (a 429).
    case api(status: Int, code: String, detail: String, retryAfter: Int?)

    var errorDescription: String? {
        switch self {
        case .http(let code, let detail): detail.isEmpty ? "The relay answered \(code)." : "\(detail) (\(code))"
        case .badResponse: "The relay sent something unexpected."
        case .api(let status, _, let detail, _): detail.isEmpty ? "The relay answered \(status)." : detail
        }
    }

    /// The HTTP status, whichever case carries it.
    var status: Int? {
        switch self {
        case .http(let status, _), .api(let status, _, _, _): status
        case .badResponse: nil
        }
    }

    /// The machine code of an account route's refusal (`invalid_credentials`, `email_in_use`, …).
    var code: String? {
        if case .api(_, let code, _, _) = self { code } else { nil }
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
