//  HTTPServer.swift — a small HTTP/1.1 server on Network.framework, for Relay mode.
//  One request per connection (Connection: close), JSON responses and Server-Sent Events.

import Foundation
import Network

/// One request, read whole.
struct HTTPRequest: Sendable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]  // names in lower case
    var body: Data
    var arrived = ContinuousClock.now  // when its last byte was there
}

/// Why the bytes of a connection are no request: answered 400, or 413 when too large.
enum HTTPParseError: Error {
    case malformed
    case tooLarge
}

/// Reads requests out of bytes. It knows no connection, so that tests can feed it piece by piece.
enum HTTPParser {
    static let maxBody = 40 * 1024 * 1024
    private static let headEnd = Data("\r\n\r\n".utf8)

    /// Reads a request once the buffer holds all of it.
    ///
    /// Without a Content-Length it has no body: a chunked one is not read.
    ///
    /// After every piece that arrives, `HTTPServer.read` asks this again with everything received so far, on the
    /// server's queue, a line of work that is apart from the screen. An ask with photos comes in many pieces, so for
    /// most of them the answer is to read more. The call that finds the request complete also notes the moment, in
    /// `arrived`, and `TimeLimit` counts the time of an ask from there. Nobody has checked a token yet: anyone on the
    /// network can send these bytes, and none of them may stop the app.
    ///
    /// - Parameter buffer: `Data`, what the connection has sent so far.
    /// - Returns: `HTTPRequest?`, nil means "read more".
    /// - Throws: `HTTPParseError.malformed`, also when the head has no end after 64 KB, or `.tooLarge` for a body over
    ///   `maxBody`.
    static func parse(_ buffer: Data) throws -> HTTPRequest? {
        guard let split = buffer.range(of: headEnd) else {
            if buffer.count > 64 * 1024 { throw HTTPParseError.malformed }
            return nil
        }
        guard let head = String(data: buffer[buffer.startIndex..<split.lowerBound], encoding: .utf8) else {
            throw HTTPParseError.malformed
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { throw HTTPParseError.malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(
                in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { throw HTTPParseError.malformed }
        guard length <= maxBody else { throw HTTPParseError.tooLarge }
        guard buffer.endIndex - split.upperBound >= length else { return nil }

        let target = requestLine[1].split(separator: "?", maxSplits: 1)
        var query: [String: String] = [:]
        if target.count == 2 {
            for pair in target[1].split(separator: "&") {
                // Empty parts are kept: "=" alone has no other, and the first one is read below.
                let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let value = parts.count == 2 ? String(parts[1]) : ""
                query[String(parts[0])] =
                    value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
            }
        }
        return HTTPRequest(
            method: String(requestLine[0]).uppercased(), path: String(target.first ?? "/"), query: query,
            headers: headers, body: Data(buffer[split.upperBound..<(split.upperBound + length)]))
    }

    /// Splits a multipart/form-data body into its fields and files. A part with a filename is a file.
    ///
    /// `RelayCore.ask` calls this once the token is accepted and the request has an Idempotency-Key, the id that stays
    /// the same when a phone sends an ask again. The form was written on the phone by `multipartBody`, and a test in
    /// `RelayModeTests` checks that what one writes the other reads. Nothing is judged here: `RelayCore.ask` then looks
    /// at how many photos there are, how large they are, and whether they are JPEGs. In the Rust relay
    /// `parse_multipart` has this place.
    ///
    /// - Parameters:
    ///   - body: `Data`.
    ///   - contentType: `String`, the request's header, which names the boundary.
    /// - Returns: `(fields: [String: String], files: [(name: String, data: Data)])`, the files in the order they were
    ///   sent, both empty without a boundary.
    static func multipart(body: Data, contentType: String) -> (
        fields: [String: String], files: [(name: String, data: Data)]
    ) {
        var fields: [String: String] = [:]
        var files: [(name: String, data: Data)] = []
        guard let marker = contentType.range(of: "boundary=") else { return (fields, files) }
        let boundary =
            contentType[marker.upperBound...].split(separator: ";").first.map(String.init)?
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) ?? ""
        guard !boundary.isEmpty else { return (fields, files) }
        // A delimiter line is "--boundary" at the very start, then CRLF + "--boundary" before every later part.
        let separator = Data("\r\n--\(boundary)".utf8)
        guard var start = body.range(of: Data("--\(boundary)".utf8)) else { return (fields, files) }
        while let next = body.range(of: separator, in: start.upperBound..<body.endIndex) {
            // Skip the CRLF that ends the delimiter line.
            let from = start.upperBound + 2
            let to = next.lowerBound
            start = next
            guard from <= to, let split = body.range(of: headEnd, in: from..<to) else { continue }
            let header = String(decoding: body[from..<split.lowerBound], as: UTF8.self)
            let content = Data(body[split.upperBound..<to])
            guard let name = quoted("name", in: header) else { continue }
            if header.contains("filename=") {
                files.append((name, content))
            } else {
                fields[name] = String(decoding: content, as: UTF8.self)
            }
        }
        return (fields, files)
    }

    /// Reads a quoted value out of a part's header: `images` from `name="images"`.
    ///
    /// Each part of the form passes through here, and `multipart` leaves out one without a name. The name says what the
    /// part is: `RelayCore.ask` looks for `deadline_s`, `note` and `images`. The first match in the header counts,
    /// which fits the order in which `multipartBody` writes them, the name before the file name.
    ///
    /// - Parameters:
    ///   - key: `String`.
    ///   - header: `String`, all the header lines of the part.
    /// - Returns: `String?`, nil when the key is not there.
    private static func quoted(_ key: String, in header: String) -> String? {
        guard let range = header.range(of: "\(key)=\"") else { return nil }
        return header[range.upperBound...].split(separator: "\"", omittingEmptySubsequences: false).first.map(
            String.init)
    }
}

/// The way back to whoever asked, as `RelayCore` sees it: a whole reply (`send`), or `startEvents`, events, `finish`.
///
/// `HTTPResponder` writes to a phone's connection (Relay mode), `DirectResponder` to the app itself (direct mode).
protocol Responder: Sendable {
    /// Sends a whole JSON response and ends it.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - json: `Data`, empty for a response without a body.
    func send(status: Int, json: Data)

    /// Opens an event stream (status 200), which stays open until `finish()`.
    func startEvents()

    /// Sends one Server-Sent Event, after `startEvents()`.
    ///
    /// - Parameters:
    ///   - name: `String`, accepted, answer, timeout, review or done.
    ///   - json: `Data`, on one line.
    func event(_ name: String, _ json: Data)

    /// Ends the event stream.
    func finish()
}

extension Responder {
    /// Sends a refusal in the form the Mac relay gives it, `{"detail": "…"}`, through `send(status:json:)`.
    ///
    /// Every refusal of `RelayCore` goes out through here: from `RelayCore.handle` when the token is wrong or the route
    /// unknown, from `RelayCore.ask` when the key, the form or the session is not in order, and from
    /// `RelayCore.history` and `RelayCore.end` for a session they do not know. In Relay mode `HTTPServer.read` also
    /// refuses here what can never become a request. `HTTPResponder.send` then writes the refusal to the phone's
    /// connection, and in direct mode `DirectResponder.send` hands it to `DirectTransport` as the reply. On the phone
    /// `RelayClient.refusal` takes the sentence out again, for the card of the question or for the banner. Once
    /// `startEvents` has run a refusal is no longer possible, and what goes wrong is told by the `done` event.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - detail: `String`, the sentence for the user.
    func send(status: Int, detail: String) {
        send(status: status, json: (try? JSONEncoder().encode(["detail": detail])) ?? Data())
    }
}

/// Writes the response of one connection. Sends are ordered by Network.framework.
final class HTTPResponder: Responder, @unchecked Sendable {
    private let connection: NWConnection
    private static let reasons = [
        200: "OK", 201: "Created", 204: "No Content", 400: "Bad Request", 401: "Unauthorized",
        404: "Not Found", 409: "Conflict", 413: "Content Too Large",
        415: "Unsupported Media Type", 422: "Unprocessable Content", 500: "Internal Server Error",
    ]

    /// Takes over a connection whose request was read.
    ///
    /// `HTTPServer.read` makes one when a request is complete, and also when it has to refuse what came in. With a good
    /// request it goes through the handler to `RelayCore.handle`, and from there to the route that answers. A
    /// connection carries one request only, so the responder is never used for a second one.
    ///
    /// - Parameter connection: `NWConnection`.
    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// Sends a whole JSON response, then closes the connection.
    ///
    /// In Relay mode `RelayCore.handle` and its short routes answer with this, through the `Responder` protocol: the
    /// health check, the warm-up, everything about sessions. In direct mode `DirectResponder.send` answers instead. It
    /// returns at once and the system sends the bytes on its own. Only when they are handed over does the connection
    /// close. On the phone `RelayClient.send` waits for the whole of it. For an ask that was accepted there is no such
    /// reply: an event stream takes its place.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - json: `Data`, empty for a response without a body.
    func send(status: Int, json: Data) {
        let head =
            "HTTP/1.1 \(status) \(Self.reasons[status] ?? "OK")\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(json.count)\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(head.utf8) + json, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    /// Opens an event stream (status 200). The connection stays open until `finish()`.
    ///
    /// `RelayCore.run` calls this for a new ask before it starts the model call, and `RelayCore.replay` for one that
    /// was answered before. On the phone the wait in `URLSessionTransport.lines` ends with this head, and every `event`
    /// that follows arrives as lines of the same reply. The Rust relay opens its stream with `sse` at this point.
    func startEvents() {
        let head =
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
    }

    /// Sends one Server-Sent Event.
    ///
    /// For one ask this is called from tasks that run side by side: in `RelayCore.run` one reads the model and another
    /// watches the time limit. Each event goes out as one piece, and the pieces leave in the order of the calls, so two
    /// events are never mixed. On the phone `SSEParser` puts the lines together again, and `AskItem.apply` takes the
    /// event in for the card. When the phone has gone away, nobody here is told, and the ask runs to its end all the
    /// same.
    ///
    /// - Parameters:
    ///   - name: `String`, accepted, answer, timeout, review or done.
    ///   - json: `Data`, on one line.
    func event(_ name: String, _ json: Data) {
        var data = Data("event: \(name)\ndata: ".utf8)
        data.append(json)
        data.append(Data("\n\n".utf8))
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Ends the event stream and closes the connection.
    ///
    /// Right after the `done` event `RelayCore.finish` comes here, for a live ask and for a replay. The phone sees the
    /// reply end, and since `RelayClient.ask` has read `done` before, it takes this as a good end and not as a lost
    /// connection. After a live ask `RelayCore.ask` goes on alone: it saves the ask and writes a line for the log.
    func finish() {
        connection.send(
            content: nil, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [connection] _ in connection.cancel() })
    }
}

/// Listens on a port and hands each request, once it is read, to its handler.
final class HTTPServer: @unchecked Sendable {
    /// Answers one request, in a task of its own.
    typealias Handler = @Sendable (HTTPRequest, HTTPResponder) async -> Void

    private let listener: NWListener
    private let queue = DispatchQueue(label: "askrelay.http")
    private let handler: Handler

    /// Prepares the listener. `start(onState:)` opens it.
    ///
    /// `RelayHost.start` makes the server when Relay mode comes on screen, with the name of the device and a handler
    /// that passes each request on to `RelayCore.handle`. No phone can come in before `start` is called. The app does
    /// not look for the name that is announced: a phone has the address from the QR code. `RelayServerTests` makes
    /// servers of the same kind on a free port, also to play the model provider.
    ///
    /// - Parameters:
    ///   - port: `UInt16`.
    ///   - serviceName: `String`, the name shown over Bonjour.
    ///   - handler: `@escaping Handler`.
    /// - Throws: `NWError` when there can be no such listener. A port already in use shows later, as the state
    ///   `.failed`. The check of the port never fails: every `UInt16` is one.
    init(port: UInt16, serviceName: String, handler: @escaping Handler) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { throw HTTPParseError.malformed }
        listener = try NWListener(using: parameters, on: endpointPort)
        // Advertising a Bonjour service is also what makes iOS show the local-network prompt.
        listener.service = NWListener.Service(name: serviceName, type: "_askrelay._tcp")
        self.handler = handler
    }

    /// Opens the listener. Connections are read on the server's queue.
    ///
    /// `RelayHost.start` calls this right after it has made the server, and learns through `onState` whether the port
    /// is open. It returns at once. From then on the system calls in on the server's queue, one call after the other
    /// and never on the main actor, where the screen is drawn. Every phone that connects is handed to `read`. A new
    /// state has to hop to the main actor before the screen can show it, and `RelayHost` does that.
    ///
    /// - Parameter onState: `@escaping @Sendable (NWListener.State) -> Void`, called on that queue at each change.
    func start(onState: @escaping @Sendable (NWListener.State) -> Void) {
        listener.stateUpdateHandler = onState
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, buffer: Data())
        }
        listener.start(queue: queue)
    }

    /// Takes no new connection. The asks already running still end normally.
    ///
    /// The button that ends Relay mode leads here, through `RelayHost.stop`. Each ask under way has a task of its own,
    /// which keeps the server and `RelayCore` alive until it has ended. When the app only leaves the screen nobody
    /// calls this: iPadOS suspends the whole app, with the listener and the running asks in it.
    func stop() {
        listener.cancel()
    }

    /// Reads a connection, piece after piece, until it holds a whole request, then calls the handler.
    ///
    /// What can never become a request is refused here, with 413 or 400. A connection that ends too early is closed
    /// without a reply.
    ///
    /// `start` hands every new connection to this, which then calls itself for each further piece. It never waits: the
    /// system calls back on the server's queue when the next piece is there, so a slow phone does not hold up the
    /// others. The complete request goes to the handler in a new task, away from that queue, and so to
    /// `RelayCore.handle`. The Mac relays have no counterpart of their own, because their web frameworks read the
    /// requests.
    ///
    /// - Parameters:
    ///   - connection: `NWConnection`.
    ///   - buffer: `Data`, the pieces read before.
    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            do {
                if let request = try HTTPParser.parse(buffer) {
                    let responder = HTTPResponder(connection)
                    Task { await self.handler(request, responder) }
                    return
                }
            } catch HTTPParseError.tooLarge {
                HTTPResponder(connection).send(status: 413, detail: "request too large")
                return
            } catch {
                HTTPResponder(connection).send(status: 400, detail: "malformed request")
                return
            }
            if isComplete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }
}
