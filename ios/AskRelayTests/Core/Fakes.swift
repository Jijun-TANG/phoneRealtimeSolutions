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
        /// A test calls this inside `on`, as a rule with a text from `Samples`, so that the app reads what a real relay
        /// once sent. Nothing is sent yet: the reply waits in the queue of its route until `FakeTransport.reply` hands
        /// it to a request. For one that comes late the test keeps the value first and sets its `delay` before it goes
        /// to `on`.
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
        /// Some tests need a body that is not the JSON of a relay. One hands `AppModel.photo` the first bytes of a
        /// JPEG, others let a router's web page or a crashed program answer in place of the relay, to see that nothing
        /// of it is taken for a real reply. Like every reply it waits in the queue of its route until a request comes.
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
        /// This is how a test makes the relay say no. `RelayClient.refusal` reads what is written here: with a `code`
        /// it becomes `RelayError.api`, without one `RelayError.http`, and the app model then decides by the status or
        /// the code what the user is told. With 204 it is no refusal but a success without a body, the answer to
        /// `deleteAccount`.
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
        /// `FakeTransport.reply` throws the error after it has noted the request, so a test can still count the
        /// attempt. A `URLError` means to the app that the relay was not reached, and `RelayClient.ask` answers it with
        /// another attempt. With `CancellationError` or `URLError(.cancelled)` the test plays a request that was given
        /// up, which the app must never show as a failure.
        ///
        /// - Parameter error: `any Error`, what the transport throws.
        /// - Returns: `Reply`.
        static func failure(_ error: any Error) -> Reply {
            Reply(error: error)
        }

        /// An event stream, line by line.
        ///
        /// Only the ask route gets one, because the ask is the only call whose reply the app reads while it arrives.
        /// `RelayClient.ask` takes the lines from `FakeTransport.lines` and makes events of them. With `.hang` at the
        /// end the ask stays under way, and the test decides with `resume` when it goes on. With `.fail` the connection
        /// breaks after the last line: when a network error is the reason and `done` has not come, `RelayClient.ask`
        /// asks again.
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
    /// A test, or `Bench.relayIsUp` for it, calls this before the app asks for the route. It can be called again later:
    /// the new replies stand behind the last one, which then serves one more request before they have their turn. The
    /// queue is shared with `reply`, which takes from it on the thread of whatever request comes in, so both hold the
    /// same lock.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`, the path only: "/v1/search", no query.
    ///   - replies: `Reply...`, one per request, behind those already queued; the last one stays.
    func on(_ method: String, _ path: String, _ replies: Reply...) {
        lock.withLock { routes["\(method) \(path)", default: []] += replies }
    }

    /// Every request so far, in the order they were made.
    ///
    /// `reply` adds to this list the moment a request arrives, before any delay and before any error, so an attempt
    /// that failed is in it too. Most tests look at one route only and go through `Bench.sent`. The whole list is for
    /// the question in which order the routes were called, or whether anything was sent at all.
    var requests: [URLRequest] {
        lock.withLock { seen }
    }

    /// The requests one route has received.
    ///
    /// `Bench.sent` passes every question of a test on to this. It copies the whole list under the lock and picks from
    /// the copy, so it can be called while the app is still sending. The tests then count the result, or read a header
    /// or the body of one request.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`, without a query.
    /// - Returns: `[URLRequest]`, in the order they were made.
    func requests(_ method: String, _ path: String) -> [URLRequest] {
        requests.filter { $0.httpMethod == method && $0.url?.path == path }
    }

    /// How many line streams have been closed by their reader (finished, cancelled or dropped).
    ///
    /// `AskStreamTests` waits for this number to go up: it proves that `RelayClient.ask` lets go of its request once
    /// nobody reads the events any more. Each stream raises it when it ends, through the `onTermination` that `lines`
    /// gives it.
    var closedStreams: Int {
        lock.withLock { closed }
    }

    /// Records a request and takes the next reply of its route, after its delay.
    ///
    /// `data` and `lines` both begin here, so one list and one set of queues serve every request of the app. Requests
    /// run in tasks of their own and can overlap: the lock is held while the request is noted and its reply is taken,
    /// and never during the delay. So the replies are given out in the order in which the requests come in, even if the
    /// first of them is answered last.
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
    /// `RelayClient.send` calls this for every route but the ask, and `AppModel.signInWithGoogle` for Google's own
    /// server. On a phone `URLSessionTransport` stands in its place. All the work is in `reply`, and the status goes
    /// back as it was scripted: what a refusal means is for `RelayClient` to say.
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
    /// `RelayClient.ask` calls this once for each attempt of an ask. `reply` brings the script, then `deliver` writes
    /// its lines into a new stream, which keeps them until the reader comes. A stream that is to hang is put aside
    /// before that, under the lock, so that `resume` finds it by its number.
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
    /// The tests of `AppModelQueueTests` hold an answer back with this. The first lines leave a question waiting, the
    /// test does something else meanwhile, and then this call lets the rest arrive. It returns at once, while the app
    /// reads the new lines in a task of its own, so the test has to wait for their effect afterwards.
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
    /// `lines` uses it for the start of a stream and `resume` for what comes later. Writing never waits for the reader:
    /// the stream keeps every line until `RelayClient.ask` takes it out in its own task. After `.hang` nothing is
    /// closed, and the stream stays open until `resume` ends it or its reader goes away.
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
    /// `Bench` makes one for each test, and `Phone` in the live tests one for each phone. Inside the `AppEnvironment`
    /// it takes the place that `KeychainSecrets` has on a device. The bench keeps it and not the model, so a second
    /// model of the same bench finds the tokens again, as the app does at its next start.
    ///
    /// - Parameter values: `[String: String]`, by key.
    init(_ values: [String: String] = [:]) {
        self.values = values
    }

    /// Reads one secret.
    ///
    /// `AppModel.init` reads the token of every saved relay with this, and after that the model works with its own copy
    /// in `tokens`. The live tests read it directly, to see what the next start of the app would find. The lock is
    /// there because a `SecretStore` may be used from any thread.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `String?`, nil when there is none.
    func get(_ key: String) -> String? {
        lock.withLock { values[key] }
    }

    /// Stores a secret, in place of an earlier one.
    ///
    /// Two sides write here. `Bench.save` does it before the model exists, as if the phone had been paired earlier.
    /// `AppModel.setToken` does it when a sign-in succeeds, when a link pairs the phone, or when a new password brings
    /// a new token.
    ///
    /// - Parameters:
    ///   - value: `String`.
    ///   - key: `String`.
    func set(_ value: String, for key: String) {
        lock.withLock { values[key] = value }
    }

    /// Forgets a secret; nothing happens when there is none.
    ///
    /// `AppModel.setToken` calls this when it is given no token: after a sign-out, after a refusal that is final, and
    /// when a relay is removed. The tests then expect `all` to be empty, because a token left behind would sign the
    /// phone in again at the next start.
    ///
    /// - Parameter key: `String`.
    func delete(_ key: String) {
        lock.withLock { values[key] = nil }
    }

    /// Everything stored: a test compares it whole, so a secret too many shows.
    ///
    /// The tests look at it together with `AppModel.tokens`, since `AppModel.setToken` must always change both. It also
    /// shows that something was never stored: a one-time code, or the token of an Apple sign-in.
    var all: [String: String] {
        lock.withLock { values }
    }
}

/// A UserDefaults of the test's own, emptied when the test lets go of it. Never `.standard`.
final class ScratchDefaults {
    let defaults: UserDefaults
    private let suite = "askrelay-tests-\(UUID().uuidString)"

    /// Makes a suite under a name never used before.
    ///
    /// `Bench` makes one for every test, and the tests of the settings, `AppSettingsTests` and `StoredStateTests`, make
    /// their own. Tests may run side by side in one process, so with a shared store one test would read the settings of
    /// another. When the test is over, `deinit` takes the suite away again.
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
    ///
    /// The tests of the account, the links and the sign-in compare it with the exact fields they expect, so a field too
    /// many fails them as well. For an ask it is nil: that body is multipart, the form in which files travel, and is
    /// read with `bodyText`.
    var jsonBody: [String: String]? {
        httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: String]
    }

    /// The body as text: a multipart upload, or a form.
    ///
    /// An ask carries its fields and its photos one behind the other in one body, written by `multipartBody`, and the
    /// tests search this text for them. That works because their photos are short texts such as "page-1". `noteField`
    /// cuts a single field out of it.
    var bodyText: String {
        String(decoding: httpBody ?? Data(), as: UTF8.self)
    }

    /// The `note` field of an ask, nil when it has none.
    ///
    /// `AppModelQueueTests` reads it to see which words went out with a question that was tried again. The value stands
    /// in `bodyText` between the heading of the field and the next boundary, the line that separates two parts of the
    /// body.
    var noteField: String? {
        bodyText.components(separatedBy: "name=\"note\"\r\n\r\n").dropFirst().first?
            .components(separatedBy: "\r\n--").first
    }
}
