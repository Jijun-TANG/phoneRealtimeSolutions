//  Fakes.swift — the test side of the seam: a relay made of scripted replies, a secret store in
//  memory, and a UserDefaults of the test's own.

import Foundation

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A relay made of scripted replies. `on("POST", "/v1/sessions", …)` queues replies for a route;
/// each request takes the next one, and the last one stays for every request after it. A route
/// nobody scripted answers 404 with its name. Every request is recorded, in order.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    /// One scripted reply: what comes back, after how long, and how its stream ends.
    struct Reply: Sendable {
        /// What happens to a stream after its last line.
        enum Ending: Sendable {
            case finish  // the stream ends
            case fail(any Error)  // the connection breaks after the lines
            case hang  // the stream stays open until its reader goes away, or the test goes on with it (`resume`)
        }

        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// The lines `lines(for:)` delivers (nil: the body split into lines, empty ones dropped as URLSession does).
        var lines: [String]?
        var ending = Ending.finish
        /// Thrown instead of answering: `URLError(.notConnectedToInternet)` is "no network".
        var error: (any Error)?
        /// Waited before answering. A cancelled task stops waiting, as a real request would.
        var delay: Duration?

        /// A reply with this text as its body.
        ///
        /// - Parameters:
        ///   - text: `String`, sent as it is: it need not be JSON.
        ///   - status: `Int`, the HTTP status.
        ///   - headers: `[String: String]`.
        /// - Returns: `Reply`.
        static func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: Data(text.utf8))
        }

        /// A reply whose body is bytes: a photo, or a page that is no JSON.
        ///
        /// - Parameters:
        ///   - data: `Data`, the body.
        ///   - status: `Int`, the HTTP status.
        /// - Returns: `Reply`.
        static func data(_ data: Data, status: Int = 200) -> Reply {
            Reply(status: status, body: data)
        }

        /// A bare status, or a refusal: `{"detail": …}` as the ask routes answer, with `code` as the account routes do.
        ///
        /// - Parameters:
        ///   - status: `Int`, the HTTP status.
        ///   - detail: `String?`, the relay's sentence.
        ///   - code: `String?`, the refusal's machine code.
        ///   - retryAfter: `Int?`, seconds, sent as the `Retry-After` header.
        /// - Returns: `Reply`, with an empty body when there is neither a detail nor a code.
        static func status(_ status: Int, detail: String? = nil, code: String? = nil, retryAfter: Int? = nil) -> Reply {
            var object: [String: String] = [:]
            object["detail"] = detail
            object["code"] = code
            let body = object.isEmpty ? Data() : (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Reply(status: status, headers: retryAfter.map { ["Retry-After": String($0)] } ?? [:], body: body)
        }

        /// No reply: the request throws.
        ///
        /// - Parameter error: `any Error`, what the transport throws.
        /// - Returns: `Reply`.
        static func failure(_ error: any Error) -> Reply {
            Reply(error: error)
        }

        /// An event stream, line by line.
        ///
        /// - Parameters:
        ///   - lines: `[String]`, without the empty ones, as URLSession delivers them.
        ///   - ending: `Ending`, what happens after the last line.
        /// - Returns: `Reply`.
        static func stream(_ lines: [String], then ending: Ending = .finish) -> Reply {
            Reply(lines: lines, ending: ending)
        }
    }

    private let lock = NSLock()
    private var routes: [String: [Reply]] = [:]
    private var seen: [URLRequest] = []
    private var closed = 0
    private var open: [AsyncThrowingStream<String, Error>.Continuation] = []

    /// Queues replies for a route.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`, the path only: "/v1/search", no query.
    ///   - replies: `Reply...`, one per request, behind those already queued; the last one stays.
    func on(_ method: String, _ path: String, _ replies: Reply...) {
        lock.withLock { routes["\(method) \(path)", default: []] += replies }
    }

    /// Every request so far, in the order they were made.
    var requests: [URLRequest] {
        lock.withLock { seen }
    }

    /// The requests one route has received.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`, without a query.
    /// - Returns: `[URLRequest]`, in the order they were made.
    func requests(_ method: String, _ path: String) -> [URLRequest] {
        requests.filter { $0.httpMethod == method && $0.url?.path == path }
    }

    /// How many line streams have been closed by their reader (finished, cancelled or dropped).
    var closedStreams: Int {
        lock.withLock { closed }
    }

    /// Records a request and takes the next reply of its route, after its delay.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `(Reply, HTTPURLResponse)`, the scripted reply, and its response head.
    /// - Throws: the error the reply was scripted with, or `CancellationError` during the delay.
    private func reply(to request: URLRequest) async throws -> (Reply, HTTPURLResponse) {
        let key = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        let reply = lock.withLock { () -> Reply in
            seen.append(request)
            guard let queue = routes[key], let first = queue.first else {
                return .status(404, detail: "not scripted: \(key)")
            }
            if queue.count > 1 { routes[key]?.removeFirst() }
            return first
        }
        if let delay = reply.delay { try await Task.sleep(for: delay) }
        if let error = reply.error { throw error }
        guard let url = request.url,
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else { throw URLError(.badURL) }
        return (reply, response)
    }

    /// `HTTPTransport`: the scripted body in one piece.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `(Data, HTTPURLResponse)`.
    /// - Throws: the scripted error, or `CancellationError`.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (reply, response) = try await reply(to: request)
        return (reply.body, response)
    }

    /// `HTTPTransport`: the scripted lines, all at once, then the scripted ending.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the head, and the lines for one reader.
    /// - Throws: the scripted error, or `CancellationError`.
    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        let (reply, response) = try await reply(to: request)
        let lines = reply.lines ?? String(decoding: reply.body, as: UTF8.self).split(separator: "\n").map(String.init)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.closed += 1 } }
        if case .hang = reply.ending { lock.withLock { open.append(continuation) } }
        Self.deliver(lines, then: reply.ending, to: continuation)
        return (response, stream)
    }

    /// Goes on with a stream that hangs.
    ///
    /// - Parameters:
    ///   - index: `Int`, 0 for the first stream that was left open.
    ///   - lines: `[String]`.
    ///   - ending: `Reply.Ending`, `.hang` to leave it open again.
    func resume(_ index: Int, _ lines: [String], then ending: Reply.Ending = .finish) {
        Self.deliver(lines, then: ending, to: lock.withLock { open[index] })
    }

    /// Writes lines into a stream, then ends it as scripted.
    ///
    /// - Parameters:
    ///   - lines: `[String]`.
    ///   - ending: `Reply.Ending`.
    ///   - stream: `AsyncThrowingStream<String, Error>.Continuation`.
    private static func deliver(
        _ lines: [String], then ending: Reply.Ending, to stream: AsyncThrowingStream<String, Error>.Continuation
    ) {
        for line in lines { stream.yield(line) }
        switch ending {
        case .finish: stream.finish()
        case .fail(let error): stream.finish(throwing: error)
        case .hang: break
        }
    }
}

/// The Keychain, in memory.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    /// Starts empty, or with the secrets of a phone already in use.
    ///
    /// - Parameter values: `[String: String]`, by key.
    init(_ values: [String: String] = [:]) {
        self.values = values
    }

    /// Reads one secret.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `String?`, nil when there is none.
    func get(_ key: String) -> String? {
        lock.withLock { values[key] }
    }

    /// Stores a secret, in place of an earlier one.
    ///
    /// - Parameters:
    ///   - value: `String`.
    ///   - key: `String`.
    func set(_ value: String, for key: String) {
        lock.withLock { values[key] = value }
    }

    /// Forgets a secret; nothing happens when there is none.
    ///
    /// - Parameter key: `String`.
    func delete(_ key: String) {
        lock.withLock { values[key] = nil }
    }

    /// Everything stored: a test compares it whole, so a secret too many shows.
    var all: [String: String] {
        lock.withLock { values }
    }
}

/// A UserDefaults of the test's own, emptied when the test lets go of it. Never `.standard`.
final class ScratchDefaults {
    let defaults: UserDefaults
    private let suite = "askrelay-tests-\(UUID().uuidString)"

    /// Makes a suite under a name never used before.
    init() {
        defaults = UserDefaults(suiteName: suite) ?? .standard  // a fresh suite name is never refused
        defaults.removePersistentDomain(forName: suite)
    }

    /// Leaves nothing behind in the machine's preferences.
    deinit {
        defaults.removePersistentDomain(forName: suite)
    }
}

extension URLRequest {
    /// The JSON object of the body, for checking what was sent.
    var jsonBody: [String: String]? {
        httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
    }

    /// The body as text: a multipart upload, or a form.
    var bodyText: String {
        String(decoding: httpBody ?? Data(), as: UTF8.self)
    }

    /// The `note` field of an ask, nil when it has none.
    var noteField: String? {
        bodyText.components(separatedBy: "name=\"note\"\r\n\r\n").dropFirst().first?
            .components(separatedBy: "\r\n--").first
    }
}
