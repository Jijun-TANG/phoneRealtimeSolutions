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

/// Writes the response of one connection. Sends are ordered by Network.framework.
final class HTTPResponder: @unchecked Sendable {
    private let connection: NWConnection
    private static let reasons = [
        200: "OK", 201: "Created", 204: "No Content", 400: "Bad Request", 401: "Unauthorized",
        404: "Not Found", 409: "Conflict", 413: "Content Too Large",
        415: "Unsupported Media Type", 422: "Unprocessable Content", 500: "Internal Server Error",
    ]

    /// Takes over a connection whose request was read.
    ///
    /// - Parameter connection: `NWConnection`.
    init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// Sends a whole JSON response, then closes the connection.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - json: `Data`, empty for a response without a body.
    func send(status: Int, json: Data = Data()) {
        let head =
            "HTTP/1.1 \(status) \(Self.reasons[status] ?? "OK")\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(json.count)\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(head.utf8) + json, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    /// Sends a refusal in the form the Mac relay gives it, `{"detail": "…"}`, then closes the connection.
    ///
    /// - Parameters:
    ///   - status: `Int`.
    ///   - detail: `String`, the sentence for the user.
    func send(status: Int, detail: String) {
        send(status: status, json: (try? JSONEncoder().encode(["detail": detail])) ?? Data())
    }

    /// Opens an event stream (status 200). The connection stays open until `finish()`.
    func startEvents() {
        let head =
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
    }

    /// Sends one Server-Sent Event.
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
    func stop() {
        listener.cancel()
    }

    /// Reads a connection, piece after piece, until it holds a whole request, then calls the handler.
    ///
    /// What can never become a request is refused here, with 413 or 400. A connection that ends too early is closed
    /// without a reply.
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
