//  RelayServerTests.swift — Relay mode as a phone meets it: the real routes behind the real HTTP server, on a port of
//  this machine. Its history goes to a folder of the test's own. Xcode only.

import Foundation
import Network
import Testing

@testable import AskRelay

/// What a paired phone can send, and what it gets back. No model is called: the demo model answers, or nobody does.
struct RelayServerTests {
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
    /// A provider whose address nobody listens on: every ask fails at once.
    private static let nobody = LLMSettings(provider: "openai", baseURL: "http://127.0.0.1:1", model: "none")
    private static let demo = LLMSettings(provider: "fake")

    /// A relay that runs, and the phone beside it.
    private struct Bench {
        let core: RelayCore
        let server: HTTPServer
        let base: URL
        /// One line for each ask the relay has run. A replay writes none.
        let runs: Locked<[String]>

        /// Starts a relay.
        ///
        /// - Parameters:
        ///   - settings: `LLMSettings`, who answers.
        ///   - folder: `URL`, its history: that of an earlier relay is a restart.
        ///   - age: `Duration`, how long ago each request came in, to meet the end of a time limit without the wait.
        /// - Throws: when no port of twenty is free, which fails the test.
        init(_ settings: LLMSettings, in folder: URL, age: Duration = .zero) async throws {
            let runs = Locked<[String]>([])
            let core = RelayCore(
                token: "secret", name: "iPad", kind: "ipad", settings: settings, apiKey: "", folder: folder
            ) { runs.value.append($0) }
            self.core = core
            self.runs = runs
            (server, base) = try await RelayServerTests.listen { request, responder in
                var request = request
                request.arrived -= age
                await core.handle(request, responder)
            }
        }

        /// Sends one request and reads the whole reply.
        ///
        /// - Parameters:
        ///   - method: `String`.
        ///   - path: `String`, with its query.
        ///   - headers: `[String: String]`, besides the token.
        ///   - body: `Data?`.
        /// - Returns: `(status: Int, text: String)`.
        /// - Throws: `URLError` when the relay does not answer.
        func send(_ method: String, _ path: String, headers: [String: String] = [:], body: Data? = nil) async throws
            -> (status: Int, text: String)
        {
            var request = URLRequest(url: try #require(URL(string: base.absoluteString + path)))
            request.httpMethod = method
            request.allHTTPHeaderFields = headers.merging(["Authorization": "Bearer secret"]) { $1 }
            request.httpBody = body
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
        }

        /// Counts the asks the relay has run, once there are this many: it writes a line after `done` has gone out.
        ///
        /// - Parameter expected: `Int`.
        /// - Returns: `Int`, fewer when they do not come within a second or so.
        func ran(_ expected: Int) async -> Int {
            for _ in 0..<500 where runs.value.count < expected { try? await Task.sleep(for: .milliseconds(2)) }
            return runs.value.count
        }

        /// Opens a session.
        ///
        /// - Returns: `String`, its id.
        /// - Throws: `URLError`, or what decoding the reply throws.
        func session() async throws -> String {
            let reply = try await send("POST", "/v1/sessions")
            return try Wire.decoder.decode(SessionInfo.self, from: Data(reply.text.utf8)).sessionId.uuidString
        }

        /// Sends an ask of one photo.
        ///
        /// - Parameters:
        ///   - session: `String`.
        ///   - key: `UUID`, its Idempotency-Key.
        ///   - deadline: `String?`, the field `deadline_s` as it is, nil to leave it out.
        ///   - note: `String?`, the field `note`, nil to leave it out.
        /// - Returns: `(status: Int, done: AskResult?, text: String)`, `done` nil without that event.
        /// - Throws: `URLError` when the relay does not answer.
        func ask(_ session: String, key: UUID = UUID(), deadline: String? = "5", note: String? = nil) async throws
            -> (status: Int, done: AskResult?, text: String)
        {
            var fields: [String: String] = [:]
            fields["deadline_s"] = deadline
            fields["note"] = note
            let reply = try await send(
                "POST", "/v1/sessions/\(session)/asks",
                headers: [
                    "Idempotency-Key": key.uuidString, "Content-Type": "multipart/form-data; boundary=B",
                ],
                body: multipartBody(boundary: "B", images: [RelayServerTests.jpeg], fields: fields))
            var parser = SSEParser()
            var done: AskResult?
            for line in reply.text.components(separatedBy: "\n") {
                if let (name, data) = parser.feed(line),
                    case .done(let result)? = AskEvent.decode(name: name, data: data)
                {
                    done = result
                }
            }
            return (reply.status, done, reply.text)
        }
    }

    /// Opens a server on a free port of this machine.
    ///
    /// - Parameter handler: `@escaping HTTPServer.Handler`.
    /// - Returns: `(HTTPServer, URL)`, the server and its address.
    /// - Throws: when no port of twenty is free, which fails the test.
    private static func listen(_ handler: @escaping HTTPServer.Handler) async throws -> (HTTPServer, URL) {
        for _ in 0..<20 {
            let port = UInt16.random(in: 49152...65535)
            let server = try HTTPServer(port: port, serviceName: "AskRelay test", handler: handler)
            let (states, continuation) = AsyncStream.makeStream(of: NWListener.State.self)
            server.start { continuation.yield($0) }
            waiting: for await state in states {
                switch state {
                case .ready: return (server, try #require(URL(string: "http://127.0.0.1:\(port)")))
                case .failed, .waiting, .cancelled: break waiting
                default: continue
                }
            }
        }
        throw URLError(.cannotConnectToHost)
    }

    /// Gives a test a folder of its own, and removes it afterwards.
    ///
    /// - Parameter body: `(URL) async throws -> Void`, the test.
    /// - Throws: what the test throws.
    private func inFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = URL.temporaryDirectory.appending(path: "relay-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// `Int` of "nan" or "1e400" stops the app, and the class with it: each of these is refused, and the relay goes on.
    @Test func aTimeLimitThatIsNotOfferedIsRefusedAndTheRelayGoesOn() async throws {
        try await inFolder { folder in
            let relay = try await Bench(Self.demo, in: folder)
            let session = try await relay.session()
            for text in ["-5", "10.7", "", "ten", "nan", "-nan", "inf", "-inf", "1e400", "1e19"] {
                let refused = try await relay.ask(session, deadline: text)
                #expect(refused.status == 422 && refused.text.contains("deadline_s"), "deadline_s=\(text)")
                #expect(try await relay.send("GET", "/healthz").status == 200)
            }
            #expect(relay.runs.value.isEmpty)
            for text in ["5", "10.0", nil] {
                let answered = try await relay.ask(session, deadline: text)
                #expect(answered.done?.status == "answered" && answered.done?.deadlineS == (text == "5" ? 5 : 10))
            }
        }
    }

    /// A failure is not settled: the same key runs again under the same ask id, also after a restart, until there is an
    /// answer. That one is replayed.
    @Test func aFailedAskRunsAgainWithItsKey() async throws {
        try await inFolder { folder in
            var relay = try await Bench(Self.nobody, in: folder)
            let session = try await relay.session()
            let key = UUID()
            let first = try await relay.ask(session, key: key)
            let askID = try #require(first.done?.askId)
            #expect(first.done?.status == "failed")
            let second = try await relay.ask(session, key: key)
            #expect(second.done?.status == "failed" && second.done?.askId == askID)
            #expect(await relay.ran(2) == 2)

            relay.server.stop()
            relay = try await Bench(Self.demo, in: folder)
            let answered = try await relay.ask(session, key: key)
            #expect(answered.done?.status == "answered" && answered.done?.askId == askID)
            #expect(answered.done?.issues == [])
            #expect(await relay.ran(1) == 1)
            let replayed = try await relay.ask(session, key: key)
            #expect(replayed.done?.status == "answered" && relay.runs.value.count == 1)
            let history = try await relay.send("GET", "/v1/sessions/\(session)")
            let asks = try Wire.decoder.decode(SessionDetail.self, from: Data(history.text.utf8)).asks
            #expect(asks.map(\.askId) == [askID] && asks.map(\.status) == ["answered"])
        }
    }

    /// A phone may ask again the moment it reads `done`: the failure is off the books by then.
    ///
    /// It fails only when that comes late, by 20 ms or so. The order itself is in `RelayCore.ask`.
    @Test func aFailedAskCanBeSentAgainTheMomentItEnds() async throws {
        try await inFolder { folder in
            let relay = try await Bench(Self.nobody, in: folder)
            let session = try await relay.session()
            for number in 1...25 {
                let key = UUID()
                for _ in 0..<2 { #expect(try await relay.ask(session, key: key).done?.status == "failed") }
                #expect(await relay.ran(2 * number) == 2 * number)
            }
        }
    }

    /// While an ask runs, its key joins it: one run, the same result for both.
    @Test func aKeySentAgainWhileItsAskRunsJoinsIt() async throws {
        try await inFolder { folder in
            let relay = try await Bench(Self.demo, in: folder)
            let session = try await relay.session()
            let key = UUID()
            async let one = relay.ask(session, key: key)
            async let other = relay.ask(session, key: key)
            let (first, second) = try await (one, other)
            #expect(first.done?.status == "answered" && second.done?.status == "answered")
            #expect(first.done?.askId == second.done?.askId)
            #expect(await relay.ran(1) == 1)
        }
    }

    /// The words typed on Try again: the model gets the note of the try that runs, not that of the one that failed. The
    /// demo model takes none.
    ///
    /// This provider repeats what it was sent, in its errors and, on the last try, in what it says of the photo. The log
    /// shows none of it.
    @Test func theNoteOfEachTryReachesTheModel() async throws {
        let asked = Locked<[[String]]>([])
        let (model, address) = try await Self.listen { request, responder in
            let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any]
            let texts = (try? RelayModeTests.userTexts(body ?? [:])) ?? []
            asked.value.append(texts)
            guard asked.value.count == 3 else { return responder.send(status: 500, detail: "cannot read \(texts)") }
            let reply =
                #"{"answers":[{"answer":"B","confidence":1}],"reviews":[],"issues":["\#(texts[0]) Not found."]}"#
            let chunk = ["choices": [["delta": ["content": reply], "finish_reason": "stop"]]]
            responder.startEvents()
            responder.event("message", (try? JSONSerialization.data(withJSONObject: chunk)) ?? Data())
            responder.finish()
        }
        defer { model.stop() }
        try await inFolder { folder in
            let settings = LLMSettings(provider: "openai", baseURL: address.absoluteString, model: "any")
            let relay = try await Bench(settings, in: folder)
            let session = try await relay.session()
            let key = UUID()
            let notes = [nil, "Answer the question(s) in the photo.\nSeulement la 2ᵉ.", "Réponds en un mot."]
            var last: AskResult?
            for note in notes { last = try await relay.ask(session, key: key, note: note).done }
            #expect(asked.value == notes.map { [$0 ?? "Answer the question(s) in the photo."] })
            #expect(last?.status == "answered" && last?.issues == ["Réponds en un mot. Not found."])
            // The line is written just after `done`.
            _ = await relay.ran(notes.count)
            #expect(relay.runs.value.map { $0.prefix { $0 != " " } } == ["failed", "failed", "answered"])
            #expect(relay.runs.value.allSatisfy { $0.hasSuffix(" · any") }, "\(relay.runs.value)")
        }
        try await inFolder { folder in
            let relay = try await Bench(Self.demo, in: folder)
            #expect(try await relay.ask(relay.session(), note: "fake:fail").done?.status == "answered")
        }
    }

    /// A model that does not end its reply is cut at the limit and the 30 s after it, and the card gets that reason,
    /// however far the reply had come. An answer already out stays out.
    @Test(arguments: [
        nil, "", #"{"choices":[{"delta":{"content":"{\"answers\":[{\"answer\":\"B\",\"confidence\":1}],"}}]}"#,
    ])
    func aModelThatNeverEndsIsCutAndTheReasonSaysSo(reply: String?) async throws {
        let (model, address) = try await Self.listen { _, responder in
            if let reply {
                responder.startEvents()
                responder.event("message", Data(reply.utf8))
            }
            try? await Task.sleep(for: .seconds(5))  // longer than the ask has left
        }
        defer { model.stop() }
        try await inFolder { folder in
            let settings = LLMSettings(provider: "openai", baseURL: address.absoluteString, model: "slow")
            let relay = try await Bench(settings, in: folder, age: .seconds(33))
            let cut = try await relay.ask(relay.session(), deadline: "5")
            #expect(cut.done?.status == "failed" && cut.done?.issues == ["no reply within 35 s"])
            #expect(
                cut.text.contains("event: timeout") && cut.text.contains("event: answer") == (reply?.isEmpty == false))
            #expect(try #require(cut.done?.totalMs) >= 35_000)
        }
    }
}
