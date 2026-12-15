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
        /// It puts together what `RelayHost.start` puts together on an iPad: a `RelayCore`, and an `HTTPServer` that
        /// hands each request to it. `listen` finds the port. The relay writes its lines into `runs` while the test may
        /// be reading them, so the list is behind a lock. With `age` a request is dated back before `RelayCore.handle`
        /// sees it, and then its time is nearly over from the start.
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
        /// This is the phone of these tests. Its requests go through `URLSession` to a port of the same machine, so
        /// `HTTPServer` and `HTTPParser` do their real work. The token is the one `Bench.init` has given the relay. For
        /// an ask it only comes back when the relay has closed the connection, which is after `done`.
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
        /// At the end of an ask `RelayCore.ask` first sends `done`, then saves the ask, and writes its line last. A
        /// test that has just read `done` can therefore be a moment too early. That is why this looks again every 2 ms,
        /// up to a limit, instead of reading `runs` once. It returns the number it has found, so a run too many is
        /// noticed as well.
        ///
        /// - Parameter expected: `Int`.
        /// - Returns: `Int`, fewer when they do not come within a second or so.
        func ran(_ expected: Int) async -> Int {
            for _ in 0..<500 where runs.value.count < expected { try? await Task.sleep(for: .milliseconds(2)) }
            return runs.value.count
        }

        /// Opens a session.
        ///
        /// The tests call it before their first ask, as `ensureSession` does in the app, because `RelayCore.ask`
        /// refuses a session it does not know. Until an ask of this session is stored, only the memory of the running
        /// relay holds it. The id is kept as a text: the tests just put it into a path.
        ///
        /// - Returns: `String`, its id.
        /// - Throws: `URLError`, or what decoding the reply throws.
        func session() async throws -> String {
            let reply = try await send("POST", "/v1/sessions")
            return try Wire.decoder.decode(SessionInfo.self, from: Data(reply.text.utf8)).sessionId.uuidString
        }

        /// Sends an ask of one photo.
        ///
        /// The form comes from `multipartBody`, the same that `RelayClient.ask` uses, and the photo is a few bytes that
        /// begin like a JPEG. `send` brings back the whole stream as one text. `SSEParser` and `AskEvent.decode` then
        /// look for `done` in it, as they do on the phone. Without a key of its own each call is a new question; a test
        /// that wants to send the same one again names the key.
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
    /// `Bench.init` opens the relay with it, and some tests open a second server for a model of their own.
    /// `HTTPServer.start` reports each change of its state on a queue of its own, and an `AsyncStream` carries these
    /// reports to the test, which waits for `ready` before it sends anything. If the port is taken, another one is
    /// tried, chosen by chance like the first.
    ///
    /// - Parameter handler: `@escaping HTTPServer.Handler`.
    /// - Returns: `(HTTPServer, URL)`, the server and its address.
    /// - Throws: when no port of twenty is free, which fails the test.
    static func listen(_ handler: @escaping HTTPServer.Handler) async throws -> (HTTPServer, URL) {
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
    /// `RelayCore` keeps its history and the photos there, and not in the folder of the app. The tests of this suite
    /// may run at the same time, and with a folder for each of them no relay reads the asks of another.
    /// `aFailedAskRunsAgainWithItsKey` starts two relays in the same folder, one after the other, to play a restart.
    ///
    /// - Parameter body: `(URL) async throws -> Void`, the test.
    /// - Throws: what the test throws.
    private func inFolder(_ body: (URL) async throws -> Void) async throws {
        let folder = URL.temporaryDirectory.appending(path: "relay-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    /// `Int` of "nan" or "1e400" stops the app, and the class with it: each of these is refused, and the relay goes on.
    ///
    /// The demo model would answer every ask, so a refusal can only come from `RelayCore.ask`, which reads the field
    /// before it starts anything. After each text `/healthz` is asked: relay and test are one program, and a crash
    /// would end both. No line in `runs` means that no ask has begun. The second loop sends three good values to the
    /// same relay, the last one being no value at all, which gives ten seconds.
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
    ///
    /// The first relay calls a model at an address where nobody listens, so both runs end as `failed`. The test waits
    /// for both lines in `runs`, because the history has been written by then. Then it stops this server and starts a
    /// second relay with the demo model in the same folder, which knows the session and the key from that history. The
    /// ask runs once more and is answered this time, and the request after that only gets the same answer again. In the
    /// history of the session the ask is there once, as answered.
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
    ///
    /// Each key is sent twice without a pause: the second request leaves as soon as the first has read its `done`.
    /// `RelayCore.ask` must have taken the key out of `running` by then, or the second one would join the run that is
    /// just ending and get its failure, without a run of its own. The lines in `runs` tell the two apart: there must be
    /// two for every key. It is done with many keys, because such a mistake only shows now and then.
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
    ///
    /// `async let` sends both requests at the same moment, each on a connection of its own. `RelayCore` is an actor, so
    /// it takes them one after the other: the first starts the run and leaves its task in `running`, and the second
    /// finds that task and waits for its end. One ask id for both and one line in `runs` prove that the model was
    /// called once. A phone does the same when its connection breaks and it asks again.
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
    ///
    /// Two servers run beside the test: the relay, and one that plays a provider like OpenAI and writes down what it is
    /// asked. The same key is tried three times, each time with another note. The first two tries fail at that
    /// provider, so `RelayCore.ask` runs the ask again, and the third one is answered. `userTexts` reads on the
    /// provider's side what `LLMClient` has put into each request. The last part sends the note `fake:fail`, with which
    /// the fake model of the Mac relays would fail, and the demo model answers all the same.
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
    ///
    /// Two servers run beside the test, both on ports of their own: the relay under test, and one opened by `listen`
    /// that plays the model and goes silent after its first words. `RelayCore.ask` waits for it with a `TimeLimit`, as
    /// `run_ask` does on the Mac with a cap of its own. To keep the test short the ask starts with most of its time
    /// gone already. The test runs once for each amount of text the model has sent, from nothing at all to a complete
    /// answer, and each time the stream has to end with `done` and the reason.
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
