//  Wire.swift — the ask contract of docs/BUILD_PLAN.md §6, shared by the phone and by Relay mode.
//  DTOs mirror the JSON field for field (snake_case on the wire).

import Foundation

// MARK: - Wire types

/// A relay this phone knows, as it is kept in UserDefaults. Its token is not here: that one is in the Keychain.
struct RelayProfile: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var name: String
    var kind: String  // "mac" | "ipad" | "iphone", and "direct" for this device itself, which no relay ever says
    var baseURL: URL
}

/// `GET /healthz`: who answers at an address.
struct Health: Codable, Sendable {
    let ok: Bool
    let name: String
    let kind: String
}

/// `POST /v1/sessions`: the new session, and what the relay offers in it.
struct SessionInfo: Codable, Sendable {
    let sessionId: UUID
    let provider: String
    let deadlines: [Int]
    let defaultDeadlineS: Double
    let profiles: [String: String]  // time limit → the model that answers it
}

/// One choice of a multiple-choice question.
struct Choice: Codable, Hashable, Sendable {
    let label: String
    let text: String
    let keyError: String  // why this choice is wrong, empty for the right one
}

/// One question read from the photo, with its answer and the explanation.
struct Question: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let index: Int
    let kind: String  // "mcq" | "blank"
    let lang: String
    let questionText: String
    let choices: [Choice]
    let answer: String
    let answerText: String
    let accepted: [String]  // other spellings that are right too, for a blank
    let explanation: String
    let confidence: Double
}

/// One answer of the `answer` event: all there is to show before the review.
struct QuickAnswer: Codable, Hashable, Sendable {
    let index: Int
    let answer: String
    let confidence: Double
}

/// The `answer` event: the answers are out, the review is still being written.
struct AnswerPayload: Codable, Sendable {
    let answers: [QuickAnswer]
    let ttfaMs: Int?
    let late: Bool
}

/// The `review` event: the model has finished.
struct ReviewPayload: Codable, Sendable {
    let questions: [Question]
    let issues: [String]
}

/// The `accepted` event: the photos are in, the model call is starting.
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
    var photosStored: Bool?  // false: the photo store did not take every photo. Relay mode has no such store: nil
}

/// One event of the ask stream. `timeout` comes only when the deadline passes without an answer, `done` is always last.
enum AskEvent: Sendable {
    case accepted(AcceptedPayload)
    case answer(AnswerPayload)
    case timeout
    case review(ReviewPayload)
    case done(AskResult)
}

/// Why a relay's reply is not what was asked for.
enum RelayError: LocalizedError, Equatable {
    case http(Int, String)  // the status and the `detail` of a refusal without a `code`
    case badResponse  // not HTTP, or a 2xx reply that is not the promised shape
    /// A refusal that names itself: the `{"detail", "code"}` body of the account routes, and the
    /// seconds of `Retry-After` when the relay sent them (a 429).
    case api(status: Int, code: String, detail: String, retryAfter: Int?)

    /// The sentence to show: the relay's own when it sent one, else its status.
    ///
    /// `AppModel.run` gets it through `localizedDescription` and writes it on the card of the failed question.
    /// `Notice.init` and `SignInError` use it for a refusal they have no sentence of their own for.
    var errorDescription: String? {
        switch self {
        case .http(let code, let detail): detail.isEmpty ? "The relay answered \(code)." : "\(detail) (\(code))"
        case .badResponse: "The relay sent something unexpected."
        case .api(let status, _, let detail, _): detail.isEmpty ? "The relay answered \(status)." : detail
        }
    }

    /// The HTTP status, whichever case carries it.
    ///
    /// What the app does after a refusal begins here as a rule. `AppModel.run` looks for a 404 and a 401,
    /// `AppModel.authorized` for a 401, and `AppModel.reloadHistory` and `AppModel.refreshAccount` for a relay that
    /// does not have the route.
    var status: Int? {
        switch self {
        case .http(let status, _), .api(let status, _, _, _): status
        case .badResponse: nil
        }
    }

    /// The machine code of an account route's refusal (`invalid_credentials`, `email_in_use`, …).
    ///
    /// Only the tests read it. The app takes the code out of the case itself: `SignInError.init` chooses its sentence
    /// by it, and `AppModel.reach` recognises a one-time code that is spent.
    var code: String? {
        if case .api(_, let code, _, _) = self { code } else { nil }
    }
}

/// JSON as it travels: snake_case on the wire, camelCase in the DTOs.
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

/// Reads Server-Sent Events from the lines of a reply.
///
/// `URLSession.AsyncBytes.lines` drops empty lines, so this reader doesn't wait for the blank line between events:
/// every `data:` line is dispatched with the last `event:` name seen.
struct SSEParser {
    private var name = "message"

    /// Takes the next line of the stream.
    ///
    /// `RelayClient.ask` makes a new parser for each connection and gives it every line in order, so a half-read event
    /// of a broken connection is forgotten with it. In the Rust relay `Flight.emit` writes an event as two lines, its
    /// name and then its JSON; on an iPad `HTTPResponder.event` does the same. What comes out here goes straight on to
    /// `AskEvent.decode`.
    ///
    /// - Parameter line: `String`, without its line break.
    /// - Returns: `(name: String, data: String)?`, the event a `data:` line completes ("message" when it was not
    ///   named), nil for every other line.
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
    /// Reads one event of the ask stream.
    ///
    /// Each pair that `SSEParser.feed` has put together comes here from `RelayClient.ask`. The event goes into the
    /// stream, where `AppModel.run` takes it up and hands it to `AppModel.apply`. A newer relay may send an event that
    /// this app does not know: it is passed over, and the ask still ends with `done`.
    ///
    /// - Parameters:
    ///   - name: `String`, what followed `event:`.
    ///   - data: `String`, what followed `data:`: one line of JSON.
    /// - Returns: `AskEvent?`, nil for an unknown name or JSON that breaks the contract: the ask goes on without that
    ///   event.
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

/// Writes the multipart/form-data body of an ask: the text fields sorted by name, then the photos.
///
/// `RelayClient.ask` calls it once for each ask, before the first attempt, and every retry sends the same bytes. In the
/// Rust relay `parse_multipart` takes the body apart again, on an iPad `HTTPParser.multipart`. The photos keep their
/// order on the way, because the relay stores them by page.
///
/// - Parameters:
///   - boundary: `String`, the one in the request's Content-Type header.
///   - images: `[Data]`, JPEG pages in the order they were taken, sent as page1.jpg, page2.jpg, …
///   - fields: `[String: String]`, name → value.
/// - Returns: `Data`
func multipartBody(boundary: String, images: [Data], fields: [String: String]) -> Data {
    var body = Data()
    /// Appends text to the body.
    ///
    /// The loop over the fields and the loop over the photos write their lines with it, so the code reads in the order
    /// of the format. A photo itself is appended without it, because a JPEG is not text.
    ///
    /// - Parameter text: `String`, with the line breaks of the format (CRLF) in it.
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
