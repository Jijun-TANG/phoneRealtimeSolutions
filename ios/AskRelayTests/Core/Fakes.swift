//  Fakes.swift — the test side of the seam: a relay made of scripted replies, a secret store in
//  memory, and a UserDefaults of the test's own.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import AskRelay

/// A relay made of scripted replies. `on("POST", "/v1/sessions", …)` queues replies for a route;
/// each request takes the next one, and the last one stays for every request after it. A route
/// nobody scripted answers 404 with its name. Every request is recorded, in order.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    struct Reply: Sendable {
        enum Ending: Sendable {
            case finish  // the stream ends
            case fail(any Error)  // the connection breaks after the lines
            case hang  // the stream stays open until its reader goes away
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

        static func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> Reply {
            Reply(status: status, headers: headers, body: Data(text.utf8))
        }

        static func data(_ data: Data, status: Int = 200) -> Reply {
            Reply(status: status, body: data)
        }

        /// A bare status, or a refusal: `{"detail": …}` as the ask routes answer, with `code` as the account routes do.
        static func status(_ status: Int, detail: String? = nil, code: String? = nil, retryAfter: Int? = nil) -> Reply {
            var object: [String: String] = [:]
            object["detail"] = detail
            object["code"] = code
            let body = object.isEmpty ? Data() : (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return Reply(status: status, headers: retryAfter.map { ["Retry-After": String($0)] } ?? [:], body: body)
        }

        static func failure(_ error: any Error) -> Reply {
            Reply(error: error)
        }

        static func stream(_ lines: [String], then ending: Ending = .finish) -> Reply {
            Reply(lines: lines, ending: ending)
        }
    }

    private let lock = NSLock()
    private var routes: [String: [Reply]] = [:]
    private var seen: [URLRequest] = []
    private var closed = 0

    /// Queues replies for `method` + `path` (the path only: "/v1/search", no query).
    func on(_ method: String, _ path: String, _ replies: Reply...) {
        lock.withLock { routes["\(method) \(path)", default: []] += replies }
    }

    /// Every request so far, in the order they were made.
    var requests: [URLRequest] {
        lock.withLock { seen }
    }

    func requests(_ method: String, _ path: String) -> [URLRequest] {
        requests.filter { $0.httpMethod == method && $0.url?.path == path }
    }

    /// How many line streams have been closed by their reader (finished, cancelled or dropped).
    var closedStreams: Int {
        lock.withLock { closed }
    }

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
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else { throw URLError(.badURL) }
        return (reply, response)
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (reply, response) = try await reply(to: request)
        return (reply.body, response)
    }

    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        let (reply, response) = try await reply(to: request)
        let lines = reply.lines ?? String(decoding: reply.body, as: UTF8.self).split(separator: "\n").map(String.init)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        continuation.onTermination = { [weak self] _ in self?.lock.withLock { self?.closed += 1 } }
        for line in lines { continuation.yield(line) }
        switch reply.ending {
        case .finish: continuation.finish()
        case .fail(let error): continuation.finish(throwing: error)
        case .hang: break
        }
        return (response, stream)
    }
}

/// The Keychain, in memory.
final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    init(_ values: [String: String] = [:]) {
        self.values = values
    }

    func get(_ key: String) -> String? {
        lock.withLock { values[key] }
    }

    func set(_ value: String, for key: String) {
        lock.withLock { values[key] = value }
    }

    func delete(_ key: String) {
        lock.withLock { values[key] = nil }
    }

    var all: [String: String] {
        lock.withLock { values }
    }
}

/// A UserDefaults of the test's own, emptied when the test lets go of it. Never `.standard`.
final class ScratchDefaults {
    let defaults: UserDefaults
    private let suite = "askrelay-tests-\(UUID().uuidString)"

    init() {
        defaults = UserDefaults(suiteName: suite) ?? .standard  // a fresh suite name is never refused
        defaults.removePersistentDomain(forName: suite)
    }

    deinit {
        defaults.removePersistentDomain(forName: suite)
    }
}

extension URLRequest {
    /// The JSON object of the body, for checking what was sent.
    var jsonBody: [String: String]? {
        httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
    }

    var bodyText: String {
        String(decoding: httpBody ?? Data(), as: UTF8.self)
    }
}
