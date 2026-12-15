//  DirectTransport.swift — the transport of the app: requests to `RelayProfile.direct` are answered inside the app by a
//  RelayCore, all others go to the network. It is what makes direct mode a relay like any other for Core.
//
//    AppModel → RelayClient → DirectTransport ─┬─ direct:// → RelayCore → LLMClient → the provider, over HTTPS
//                                              └─ http(s):// → URLSessionTransport → a Mac or an iPad
//
//  The engine is the one of Relay mode without its HTTP server: the same deadlines, the same events, and the same rule
//  for a question sent twice (one model call for one key).

import Foundation

/// HTTP for the app model, with one address that never leaves the app. `AppEnvironment.live()` makes the only one.
struct DirectTransport: HTTPTransport {
    private let network: any HTTPTransport
    private let settings: @Sendable () -> ModelSettings
    private let core: RelayCore

    /// Puts the engine beside the network. Nothing runs and nothing is read before the first request to it.
    ///
    /// - Parameters:
    ///   - network: `any HTTPTransport`, for every other address.
    ///   - settings: `@Sendable () -> ModelSettings`, called before each request to the engine. A test has its own.
    init(network: any HTTPTransport, settings: @escaping @Sendable () -> ModelSettings = { ModelSettings.load() }) {
        self.network = network
        self.settings = settings
        // No folder: nothing on this device would show an old question again, so none is written to it.
        core = RelayCore(
            token: RelayProfile.directToken, name: RelayProfile.direct.name, kind: RelayProfile.direct.kind,
            settings: LLMSettings(), apiKey: "", folder: nil, log: { _ in })
    }

    /// Sends a request and waits for the whole reply. `RelayClient` uses it for everything but an ask.
    ///
    /// - Parameter request: `URLRequest`, complete. The scheme of its address decides who answers.
    /// - Returns: `(Data, HTTPURLResponse)`, whatever its status.
    /// - Throws: what `network` throws, or `CancellationError` when the caller's task was cancelled.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard Self.isDirect(request) else { return try await network.data(for: request) }
        let (head, lines) = try await answer(request)
        var body = Data()
        for try await line in lines { body.append(Data(line.utf8)) }  // one line of JSON, or none for a 204
        return (body, head)
    }

    /// Sends a request and hands the reply over line by line while it is written: `RelayClient.ask` reads the events of
    /// an ask from it.
    ///
    /// - Parameter request: `URLRequest`, complete. The scheme of its address decides who answers.
    /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the head at once, then the lines.
    /// - Throws: what `network` throws, or `CancellationError` when the caller's task was cancelled.
    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        guard Self.isDirect(request) else { return try await network.lines(for: request) }
        return try await answer(request)
    }

    /// Whether a request is for the engine in the app.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `Bool`
    private static func isDirect(_ request: URLRequest) -> Bool {
        request.url?.scheme == RelayProfile.direct.baseURL.scheme
    }

    /// Has the engine answer a request, and returns as soon as the status is known.
    ///
    /// It stands where `HTTPServer.read` stands in Relay mode: it makes the `HTTPRequest`, then calls `RelayCore.handle`
    /// with the way back, a `DirectResponder`. The engine works in a task of its own, beside the caller. A caller that
    /// goes away cancels only its own waiting: the model call ends by itself, and the same key sent again joins it.
    ///
    /// - Parameter request: `URLRequest`, for `RelayProfile.direct`.
    /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the head, then the lines while they are
    ///   written. The stream ends without an error: what goes wrong at the provider is an event.
    /// - Throws: `CancellationError` when the caller's task was cancelled before the head came.
    private func answer(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        guard let url = request.url else { throw URLError(.badURL) }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        // Its clock starts here: reading the settings counts in the ask's `overhead_ms`.
        let received = HTTPRequest(
            method: request.httpMethod ?? "GET", path: url.path, query: [:], headers: headers,
            body: request.httpBody ?? Data())
        let (heads, head) = AsyncStream.makeStream(of: Int.self)
        let (lines, body) = AsyncThrowingStream.makeStream(of: String.self)
        Task { [core, settings] in
            let chosen = settings()
            await core.update(settings: chosen.llm, apiKey: chosen.apiKey)
            await core.handle(received, DirectResponder(head: head, body: body))
        }
        guard let status = await heads.first(where: { _ in true }),
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw CancellationError() }
        return (response, lines)
    }
}

/// The way back from the engine to `DirectTransport.answer`: what `HTTPResponder` is for a connection.
///
/// `RelayCore` writes here from its own tasks while `RelayClient` reads on the other side. Both streams keep what was not
/// read yet, so the engine never waits for the screen.
struct DirectResponder: Responder {
    let head: AsyncStream<Int>.Continuation
    let body: AsyncThrowingStream<String, Error>.Continuation

    /// Sends a whole reply: `RelayCore` answers every route but an accepted ask with it, as the last thing it does.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - json: `Data`, empty for a reply without a body.
    func send(status: Int, json: Data) {
        head.yield(status)
        if !json.isEmpty { body.yield(String(decoding: json, as: UTF8.self)) }
        finish()
    }

    /// Says that events follow (status 200). `answer` hands the lines over from here on.
    func startEvents() {
        head.yield(200)
    }

    /// Sends one event of an ask, as the two lines `SSEParser` reads on the other side.
    ///
    /// - Parameters:
    ///   - name: `String`, accepted, answer, timeout, review or done.
    ///   - json: `Data`, on one line.
    func event(_ name: String, _ json: Data) {
        body.yield("event: \(name)")
        body.yield("data: " + String(decoding: json, as: UTF8.self))
    }

    /// Ends the reply. `RelayCore` calls it after `done`, and `RelayClient.ask` then ends its own stream.
    func finish() {
        head.finish()
        body.finish()
    }
}
