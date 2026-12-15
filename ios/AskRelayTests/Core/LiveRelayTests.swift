//  LiveRelayTests.swift — the app's Core against relays that are really running: the real AppModel
//  over a real URLSession, an in-memory secret store, a UserDefaults of its own.
//
//  Linux only, and every test is disabled unless ASKRELAY_LIVE_URL is set: Xcode and the ordinary
//  `swift test` never run them. `ios/Tools/live-test.sh` starts the relays (fake model, a database
//  of their own), makes the invite and reset codes with the relay's command line, and runs this
//  file once through the Rust front door and once against the Python relay alone.

#if canImport(FoundationNetworking)
    import Foundation
    import FoundationNetworking
    import Observation
    import Testing
    @testable import AskRelay

    // MARK: - What the script hands over

    /// One run of the script: which relay, its codes, and the values the script looks for afterwards.
    enum Live {
        private static let environment = ProcessInfo.processInfo.environment

        /// The relay under test: `http://127.0.0.1:8810` (the Rust front door) or `:8811` (Python alone).
        static let url = environment["ASKRELAY_LIVE_URL"].flatMap(URL.init(string:))
        /// Whether the script has started a relay. Without one, every test here is skipped.
        ///
        /// The trait `.enabled` on the suite `LiveRelayTests` reads it before a journey starts. It only looks for an
        /// address in the environment: `ios/Tools/live-test.sh` sets `ASKRELAY_LIVE_URL` once the relay has answered
        /// `/healthz`.
        static var isOn: Bool { url != nil }
        /// The relay's address, for the tests that run only when there is one.
        ///
        /// The journeys compare the address the model has stored with it, and `web` builds the requests of the browser
        /// on it. Without a relay it is a harmless file path that nobody reads, because the whole suite is switched off
        /// then.
        static var base: URL { url ?? URL(fileURLWithPath: "/") }
        /// What a user types on the welcome screen for it: no scheme.
        ///
        /// `Phone.connect` hands it to `AppModel.connect`, as if it had been typed. `RelayAddress.typed` then puts the
        /// `http://` back, because a numeric address without a scheme counts as a relay on the local network.
        static var address: String { base.absoluteString.replacingOccurrences(of: "http://", with: "") }
        static let kind = environment["ASKRELAY_LIVE_KIND"] ?? "rust"  // "rust" | "python": who answers the ask path
        static let run = environment["ASKRELAY_LIVE_RUN"] ?? "manual"
        /// In the subject and the instructions the tests send: the script finds them in the database by it.
        ///
        /// Only the journey about the LLM settings writes it into what it sends. When the tests have ended,
        /// `ios/Tools/live-test.sh` counts the asks and the sessions that carry it. The number of the run is in it, so
        /// those of an earlier run are not counted.
        static var tag: String { "Live run \(run) \(kind)" }
        static let resetEmail = environment["ASKRELAY_LIVE_RESET_EMAIL"] ?? ""
        static let resetCode = environment["ASKRELAY_LIVE_RESET_CODE"] ?? ""
        /// Something that answers HTTP and is not a relay (the photo store), as a user would type it.
        static let notARelay = (environment["ASKRELAY_LIVE_NOT_A_RELAY"] ?? "http://127.0.0.1:9000")
            .replacingOccurrences(of: "http://", with: "")

        private static let invites = Locked(
            (environment["ASKRELAY_LIVE_INVITES"] ?? "").split(separator: ",").map(String.init))

        /// The next unused invite code made by `app.account invite`.
        ///
        /// The script makes the codes of a round with `app.account invite` before the tests start, and hands them over
        /// in `ASKRELAY_LIVE_INVITES`. `Phone.signUp` takes one for each new account. `take` removes the code from the
        /// list at the same time, so no two accounts are tried with the same one unless a journey does it on purpose.
        ///
        /// - Returns: `String`.
        /// - Throws: when the script made too few codes, which fails the test.
        static func invite() throws -> String {
            let code = invites.take()
            return try #require(code, "the script made too few invite codes (ASKRELAY_LIVE_INVITES)")
        }

        /// A new address for one user of one test. The script finds a deleted account by its end.
        ///
        /// `Phone.signUp` asks for one, and so does the journey that tries a spent invite. All runs share one database
        /// that the script never empties, which is why each address has a random part and the number of its run. After
        /// the journeys the script also searches the logs of the relays for `@example.org`, because an address must
        /// never be written there.
        ///
        /// - Parameter who: `String`, the user's part in the test: "ada", "deleted".
        /// - Returns: `String`.
        static func email(_ who: String) -> String {
            "live-\(UUID().uuidString.prefix(8).lowercased())-\(run)-\(kind)-\(who)@example.org"
        }

        /// A new password, in the one shape the script masks in everything the tests print.
        ///
        /// `Phone.signUp` calls it, and so do the journeys that choose or change a password themselves. The app sends
        /// the result to the relay like any other password. The script knows the shape in two places: it hides such a
        /// text in everything the tests print, and at the end it makes sure that no log of a relay holds one.
        ///
        /// - Returns: `String`.
        static func password() -> String {
            "pw \(UUID().uuidString)"
        }

        /// The photo every ask sends: the file the script mounts, or a few bytes that start as a JPEG does.
        static let photo: Data =
            environment["ASKRELAY_LIVE_PHOTO"].flatMap { FileManager.default.contents(atPath: $0) }
            ?? Data(base64Encoded: "/9j/4HNhbXBsZS1pbWFnZS1ieXRlcy1zYW1wbGUtaW1hZ2UtYnl0ZXM=") ?? Data()
        /// A second, different page.
        ///
        /// To tell whether a photo is a JPEG the relays only look at its first three bytes, and those it shares with
        /// `photo`. `aPhotoBecomesAnAnswerAndAReview` sends it as the second page of an ask, and
        /// `historyListsDetailsPhotoAndSearch` as an ask of its own, where the bytes that come back show which photo
        /// the relay has found.
        static var secondPhoto: Data { photo + Data("second page".utf8) }

        static let fakeAnswers: Set<String> = ["B", "Au", "C", "Molière"]
    }

    extension Locked {
        /// Takes the first element out of a list.
        ///
        /// `Live.invite` calls it to get the next code out of the list the script has made. The change itself is made
        /// in `mutate`, so reading the first element and removing it are one step for the caller. `Live.invite` turns a
        /// nil into a failed test.
        ///
        /// - Returns: `Element?`, nil when the list is empty.
        fileprivate func take<Element>() -> Element? where Value == [Element] {
            var first: Element?
            mutate { if !$0.isEmpty { first = $0.removeFirst() } }
            return first
        }

        /// Changes the value in place. Reading and writing lock one after the other: for one caller at a time.
        ///
        /// Only `take` calls it, for the list of invite codes. The closure works on a copy, which then takes the place
        /// of the value. There is never a second caller in between, because the journeys run one after the other.
        ///
        /// - Parameter change: `(inout Value) -> Void`.
        fileprivate func mutate(_ change: (inout Value) -> Void) {
            var copy = value
            change(&copy)
            value = copy
        }
    }

    // MARK: - The transport: URLSession on Linux

    /// `HTTPTransport` over FoundationNetworking's URLSession. The ask stream really streams: a data
    /// delegate cuts the body into lines as the bytes arrive and feeds them to an AsyncThrowingStream
    /// (empty lines dropped, as `URLSession.AsyncBytes.lines` drops them on a device).
    /// It also keeps what was sent and what came back, and can break the connection of an ask stream
    /// after a few lines, which is how a test loses the network.
    final class LiveTransport: NSObject, HTTPTransport, URLSessionDataDelegate, @unchecked Sendable {
        /// One request as it left, and the status that came back (nil: no answer).
        struct Exchange: Sendable {
            let method: String
            let path: String
            let authorization: String?
            let idempotencyKey: String?
            let contentType: String?
            let body: Data
            var status: Int?

            /// The body as text. The bytes of a photo do not survive it.
            ///
            /// `field` reads the form of an ask through it, and `aPhotoBecomesAnAnswerAndAReview` counts the pages of
            /// an ask in it. To find out whether two attempts sent the very same bytes, that test compares `body`
            /// instead.
            var bodyText: String { String(decoding: body, as: UTF8.self) }

            /// A text field of a multipart body.
            ///
            /// The journeys ask it what has really left the phone: the time limit under `deadline_s` and the words for
            /// the model under `note`. By then `LiveTransport.record` has kept the body and the relay has answered. A
            /// nil is worth checking too: an ask with nothing to say to the model must have no `note` at all.
            ///
            /// - Parameter name: `String`.
            /// - Returns: `String?`, nil when the body has no such field.
            func field(_ name: String) -> String? {
                guard let start = bodyText.range(of: "name=\"\(name)\"\r\n\r\n"),
                    let end = bodyText.range(of: "\r\n--", range: start.upperBound..<bodyText.endIndex)
                else { return nil }
                return String(bodyText[start.upperBound..<end.lowerBound])
            }

            /// The body when it is a JSON object of texts, as every account route gets one.
            ///
            /// The journeys read a sign-up, the exchange of a code and the opening of a session with it, field by
            /// field. It is nil for an ask, whose body is a form, and for a request without a body.
            var json: [String: String]? {
                (try? JSONSerialization.jsonObject(with: body)) as? [String: String]
            }
        }

        private typealias Head = CheckedContinuation<(HTTPURLResponse, AsyncThrowingStream<String, Error>), Error>

        /// An ask stream being read: who waits for its head, who reads its lines, and where the test cuts it.
        private struct OpenStream {
            var head: Head?
            let stream: AsyncThrowingStream<String, Error>
            let lines: AsyncThrowingStream<String, Error>.Continuation
            let exchange: Int
            var buffer = Data()
            var delivered = 0
            var cutAfter: Int?
            var isCut = false
        }

        /// A task that a `@Sendable` closure may cancel.
        private final class Running: @unchecked Sendable {
            private let lock = NSLock()
            private var task: URLSessionTask?
            private var cancelled = false

            /// Remembers the task. A cancel that came before it is carried out now.
            ///
            /// `LiveTransport.data` and `LiveTransport.lines` call it as soon as `URLSession` has made the task, and
            /// before the request starts. A cancel comes from another thread and can be earlier than the task. The lock
            /// settles which of the two was first, so that a cancel is never lost.
            ///
            /// - Parameter task: `URLSessionTask`.
            func set(_ task: URLSessionTask) {
                let cancelNow = lock.withLock { () -> Bool in
                    self.task = task
                    return cancelled
                }
                if cancelNow { task.cancel() }
            }

            /// Cancels the task, now or as soon as it is known.
            ///
            /// There are two ways to it: the cancel handler of `data` and `lines`, and in `lines` also the end of the
            /// stream when its reader goes away. Both can happen on any thread, so the task is only read under the
            /// lock, and cancelled after it. `URLSession` then ends the request with an error, which reaches the
            /// waiting caller like any other.
            func cancel() {
                let task = lock.withLock { () -> URLSessionTask? in
                    cancelled = true
                    return self.task
                }
                task?.cancel()
            }
        }

        private let lock = NSLock()
        private var exchanges: [Exchange] = []
        private var open: [Int: OpenStream] = [:]
        private var cuts = 0
        private let plain = URLSession(configuration: .ephemeral)
        private var streaming: URLSession?

        /// Opens two sessions: one for whole replies, one that reports to this object, for streams.
        ///
        /// Each `Phone` has a transport of its own from its first moment, and `web` makes one for a single request. The
        /// second session needs this object as its delegate, and that is only allowed after `super.init`. `URLSession`
        /// then calls the two `urlSession` methods on a queue of its own, beside the tests, which run on the main
        /// actor.
        override init() {
            super.init()
            streaming = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        }

        /// Everything sent so far, in order.
        ///
        /// The journeys read it after a call has come back, to see which requests that step has cost, and with which
        /// token. Other requests may be leaving at that moment, such as the warm-up that `prepare` has started, so it
        /// hands out a copy made under the lock.
        var sent: [Exchange] {
            lock.withLock { exchanges }
        }

        /// What one route has been sent.
        ///
        /// It filters the list of the property `sent`, so the order stays: the first is the oldest request of the
        /// route, the last the newest. The journeys use it to count as well, for example how often an address was
        /// tried, or that no ask has left the phone before Send.
        ///
        /// - Parameters:
        ///   - method: `String`.
        ///   - path: `String`, without a query.
        /// - Returns: `[Exchange]`, in order.
        func sent(_ method: String, _ path: String) -> [Exchange] {
            sent.filter { $0.method == method && $0.path == path }
        }

        /// The next ask streams lose their connection after four lines: `accepted` and `answer`.
        ///
        /// `aPhotoBecomesAnAnswerAndAReview` calls it just before it sends a question: with one for a single loss, and
        /// with enough of them that every attempt of `RelayClient.ask` fails. `lines` takes one off for each stream it
        /// opens and marks the stream, and `urlSession` breaks it after its fourth line. The relay only notices that a
        /// phone has gone, and carries on with the ask.
        ///
        /// - Parameter count: `Int`, how many streams.
        func cutNextStreams(_ count: Int) {
            lock.withLock { cuts = count }
        }

        /// Keeps a request that is about to leave.
        ///
        /// `data` and `lines` call it before they hand the request to `URLSession`, so a request that never arrives is
        /// in the list too, without a status. The status is written into the same place once the head of the reply has
        /// come. That happens on a thread of `URLSession` while a journey may be reading, and the lock covers both.
        ///
        /// - Parameter request: `URLRequest`.
        /// - Returns: `Int`, its place in `exchanges`, where its status goes later.
        private func record(_ request: URLRequest) -> Int {
            let exchange = Exchange(
                method: request.httpMethod ?? "GET", path: request.url?.path ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                idempotencyKey: request.value(forHTTPHeaderField: "Idempotency-Key"),
                contentType: request.value(forHTTPHeaderField: "Content-Type"), body: request.httpBody ?? Data())
            return lock.withLock {
                exchanges.append(exchange)
                return exchanges.count - 1
            }
        }

        /// `HTTPTransport`: one request and its whole reply. Cancelling the caller's task cancels the request.
        ///
        /// `RelayClient.send` comes here for every route but the ask, and `web` for the requests of the browser. It
        /// first keeps the request with `record`, then starts it and waits. The completion handler runs on a thread of
        /// `URLSession` and wakes the waiting task exactly once, with the reply or with the error. A cancel can arrive
        /// at any moment in between, and `Running` passes it on.
        ///
        /// - Parameter request: `URLRequest`.
        /// - Returns: `(Data, HTTPURLResponse)`.
        /// - Throws: the `URLError` of the session, or `badServerResponse` when the reply is not HTTP.
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let index = record(request)
            let running = Running()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let task = plain.dataTask(with: request) { [weak self] data, response, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let http = response as? HTTPURLResponse {
                            self?.lock.withLock { self?.exchanges[index].status = http.statusCode }
                            continuation.resume(returning: (data ?? Data(), http))
                        } else {
                            continuation.resume(throwing: URLError(.badServerResponse))
                        }
                    }
                    running.set(task)
                    task.resume()
                }
            } onCancel: {
                running.cancel()
            }
        }

        /// `HTTPTransport`: the response head, then the body line by line as it arrives.
        ///
        /// `RelayClient.ask` calls it once for each of its attempts. It registers the stream under the number of its
        /// task, starts the request and waits until `urlSession` has seen the first bytes of the reply. From then on
        /// two sides work at the same time: `urlSession` puts lines into the stream as they arrive, and
        /// `RelayClient.ask` takes them out. When a journey has asked for a cut, the stream is only marked here and
        /// broken later.
        ///
        /// - Parameter request: `URLRequest`.
        /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the stream ends with the body, or
        ///   with the error that broke it.
        /// - Throws: the `URLError` of the session when no head came, or `badServerResponse` when it is not HTTP.
        func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
            guard let streaming else { throw URLError(.unknown) }
            let index = record(request)
            let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
            let task = streaming.dataTask(with: request)
            let running = Running()
            running.set(task)
            continuation.onTermination = { _ in running.cancel() }  // the reader went away: so does the connection
            let identifier = task.taskIdentifier
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (head: Head) in
                    lock.withLock {
                        var state = OpenStream(head: head, stream: stream, lines: continuation, exchange: index)
                        if cuts > 0 {
                            cuts -= 1
                            state.cutAfter = 4
                        }
                        open[identifier] = state
                    }
                    task.resume()
                }
            } onCancel: {
                running.cancel()
            }
        }

        /// Gives the caller the response head, with the first bytes of the body (or at the end, for a body-less
        /// reply).
        ///
        /// Called with the lock held.
        ///
        /// Both `urlSession` methods call it: the first with every piece of the body, the second when the connection is
        /// over. Only the first call finds a `head` to answer and takes it away, because waking the same waiting task
        /// twice would stop the whole test run. `RelayClient.ask` then sees the status and knows whether the lines are
        /// events or a refusal.
        ///
        /// - Parameters:
        ///   - state: `inout OpenStream`, its `head` is taken: a caller gets only one.
        ///   - task: `URLSessionTask`, where the response is.
        private func deliverHead(_ state: inout OpenStream, of task: URLSessionTask) {
            guard let head = state.head else { return }
            state.head = nil
            if let http = task.response as? HTTPURLResponse {
                exchanges[state.exchange].status = http.statusCode
                head.resume(returning: (http, state.stream))
            } else {
                head.resume(throwing: URLError(.badServerResponse))
            }
        }

        /// Bytes have arrived: they go to the reader as lines, up to where a test cuts the connection.
        ///
        /// `URLSession` calls it on its own queue each time a piece of an ask's reply has come. A piece can end in the
        /// middle of a line, so the rest waits in `buffer` for the next piece. On the other side `RelayClient.ask`
        /// reads the lines and feeds them to `SSEParser`. If `cutNextStreams` has marked the stream, the reader gets a
        /// lost connection after the fourth line, and the request is cancelled as soon as the lock is free.
        ///
        /// - Parameters:
        ///   - session: `URLSession`, the streaming one.
        ///   - dataTask: `URLSessionDataTask`, whose stream it is.
        ///   - data: `Data`, any piece of the body.
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var cancel = false
            lock.withLock {
                guard var state = open[dataTask.taskIdentifier], !state.isCut else { return }
                deliverHead(&state, of: dataTask)
                state.buffer.append(data)
                while let newline = state.buffer.firstIndex(of: 0x0A) {
                    var line = state.buffer[state.buffer.startIndex..<newline]
                    state.buffer = Data(state.buffer[state.buffer.index(after: newline)...])
                    if line.last == 0x0D { line = line.dropLast() }
                    guard !line.isEmpty else { continue }
                    state.lines.yield(String(decoding: line, as: UTF8.self))
                    state.delivered += 1
                    if state.delivered == state.cutAfter {
                        state.isCut = true
                        state.lines.finish(throwing: URLError(.networkConnectionLost))
                        cancel = true
                        break
                    }
                }
                open[dataTask.taskIdentifier] = state
            }
            if cancel { dataTask.cancel() }
        }

        /// The connection is over: the caller still waiting for a head, or the reader of the lines, is told so.
        ///
        /// This is the last call `URLSession` makes for an ask, and it takes the stream out of `open`. When no head has
        /// come yet, the error goes to `lines`, which throws it. Otherwise the stream ends here, quietly or with the
        /// error that broke it, and `RelayClient.ask` decides whether to send the same key again. A stream that a
        /// journey has cut was ended before, so nothing more happens to it.
        ///
        /// - Parameters:
        ///   - session: `URLSession`, the streaming one.
        ///   - task: `URLSessionTask`, whose stream it was.
        ///   - error: `(any Error)?`, nil when the body is complete.
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            lock.withLock {
                guard var state = open.removeValue(forKey: task.taskIdentifier) else { return }
                if let head = state.head, let error {
                    state.head = nil
                    head.resume(throwing: error)
                    return
                }
                deliverHead(&state, of: task)
                guard !state.isCut else { return }
                if !state.buffer.isEmpty { state.lines.yield(String(decoding: state.buffer, as: UTF8.self)) }
                if let error {
                    state.lines.finish(throwing: error)
                } else {
                    state.lines.finish()
                }
            }
        }
    }

    // MARK: - One phone

    /// A phone with the app freshly installed: the real model, nothing stored.
    @MainActor
    final class Phone {
        let transport = LiveTransport()
        let secrets = MemorySecrets()
        let scratch = ScratchDefaults()
        let spoken = Locked<[String]>([])
        let model: AppModel

        /// Launches the app for the first time, with short waits between its retries.
        ///
        /// Every journey begins with one. It is the real `AppModel`, made as `AskRelayApp` makes it, but with a
        /// `LiveTransport` in place of `URLSessionTransport`, a Keychain in memory and settings of its own. No request
        /// leaves before `connect` or a link asks for one. The warm-up waits an hour between two calls, so that no loop
        /// goes on sending after its test.
        init() {
            var timing = AppModel.Timing()
            timing.warmInterval = .seconds(3600)  // one warm request per prepare(), not a loop that outlives the test
            timing.firstContactRetry = .milliseconds(50)
            timing.askRetryDelays = [.milliseconds(50), .milliseconds(100)]
            let environment = AppEnvironment(
                transport: transport, secrets: secrets, defaults: scratch.defaults,
                deviceLabel: "Live test iPhone", speak: { [spoken] text in spoken.value = spoken.value + [text] })
            model = AppModel(environment: environment, timing: timing)
        }

        /// The relay in use.
        ///
        /// This is `AppModel.activeRelay` under a shorter name. It is nil on a new phone, and `finishSignIn` sets it at
        /// the end of the first sign-in.
        var relay: RelayProfile? { model.activeRelay }
        /// The token the model calls it with.
        ///
        /// The journeys compare it before and after a step: a changed password must bring another token, and the next
        /// sign-in with the new password the same one again. It is read from the model, and `storedToken` is the other
        /// half of the check.
        var token: String? { model.activeRelay.flatMap { model.tokens[$0.id] } }
        /// The one the next launch would find: it must be the same.
        ///
        /// It looks into `MemorySecrets`, which stands for the Keychain, under the key of the active relay.
        /// `AppModel.setToken` writes both places together, and the journeys compare the two after a sign-in and after
        /// a new password.
        var storedToken: String? { model.activeRelay.flatMap { secrets.get(StoredState.tokenKey(for: $0.id)) } }

        /// Welcome screen → the relay's sign-in screen.
        ///
        /// `signUp` calls it first, and so do the journeys that sign in to an account that exists. It waits for the
        /// task of `AppModel.connect`, so the relay has been asked at `/healthz` who it is and at `/v1/auth/config`
        /// what it offers when it returns. After that `model.signIn` holds the answer, or `model.notice` the reason why
        /// there is none.
        func connect() async {
            await model.connect(to: Live.address).value
        }

        /// A new account on the relay under test, made with an invite code from the command line.
        ///
        /// Most journeys start with it, because each works with an account of its own. It goes the way a user goes:
        /// `connect`, then `AppModel.signUp`, which sends the form and ends in `finishSignIn`, where the token is kept
        /// and the session opened. When it returns, the phone shows its tabs and is ready for a photo. Both steps are
        /// checked here, so a relay that refuses one ends the test at the right place.
        ///
        /// - Parameters:
        ///   - who: `String`, goes into the email address.
        ///   - name: `String`, the account's name.
        /// - Returns: `(email: String, password: String)`, for signing in again.
        /// - Throws: when the phone is not signed in at the end, which fails the test with the reason.
        @discardableResult
        func signUp(_ who: String, name: String = "Ada Lovelace") async throws -> (email: String, password: String) {
            let email = Live.email(who)
            let password = Live.password()
            await connect()
            try #require(
                model.signIn?.config != nil, "the relay did not say what it offers: \(String(describing: model.notice))"
            )
            await model.signUp(name: name, email: email, password: password, inviteCode: try Live.invite()).value
            try #require(
                model.route == .tabs,
                "sign-up failed: \(String(describing: model.signIn?.error)) \(String(describing: model.notice))")
            return (email, password)
        }

        /// One ask, sent the way the screen sends it, awaited to its end.
        ///
        /// It does what the buttons of answer mode do: `shutter`, then `photoTaken`, and `sendPages` when the setting
        /// asks for a confirmation. Before the first tap it writes down which asks there are, to recognise the new one
        /// afterwards. Then it waits for the task of the ask and lets `finished` look at the card once more. Meanwhile
        /// the main actor is free, and the model takes in one event after the other.
        ///
        /// - Parameter pages: `[Data]`, one photo each.
        /// - Returns: `AskItem`, answered or failed.
        /// - Throws: when the ask never started, which fails the test.
        @discardableResult
        func ask(pages: [Data] = [Live.photo]) async throws -> AskItem {
            let before = Set(model.asks.map(\.id))
            var sending: Task<Void, Never>?
            for (index, page) in pages.enumerated() {
                if index > 0 { model.addPage() }
                try #require(model.shutter(), "the shutter did nothing (page \(index + 1))")
                let task = model.photoTaken(page)
                if !model.settings.confirmBeforeSending { sending = task }
            }
            if model.settings.confirmBeforeSending { sending = model.sendPages() }
            await sending?.value
            let item = try #require(
                model.asks.first { !before.contains($0.id) }, "no ask was started: \(String(describing: model.notice))")
            return try await finished(item.id)
        }

        /// The item once its stream is over (the answer frees the slot before the review has arrived).
        ///
        /// `ask` ends with it, and `aPhotoBecomesAnAnswerAndAReview` calls it for the asks it has sent without `ask`.
        /// It looks at `model.asks` through `eventually` until the phase is `done` or `failed`. The test and the model
        /// share the main actor: the model changes the item while this one sleeps between two looks.
        ///
        /// - Parameter id: `UUID`, the ask.
        /// - Returns: `AskItem`, as it is after 30 s at the latest.
        /// - Throws: when the item has left the screen, which fails the test.
        func finished(_ id: UUID) async throws -> AskItem {
            _ = await eventually {
                guard let item = self.model.asks.first(where: { $0.id == id }) else { return true }
                if case .failed = item.phase { return true }
                return item.phase == .done
            }
            return try #require(model.asks.first { $0.id == id })
        }
    }

    /// Polls the main actor until a condition holds.
    ///
    /// `Phone.finished` waits with it for the end of an ask, and the journey of answer mode watches a card and the
    /// first warm-up through it. It runs on the main actor, like the app model, and gives it away for 5 ms after each
    /// look. In that time the model takes in what the relay has sent, so a condition sees the steps one after the
    /// other. When the time is up, it looks one last time.
    ///
    /// - Parameters:
    ///   - seconds: `Double`, how long it may take.
    ///   - condition: `@MainActor () -> Bool`.
    /// - Returns: `Bool`, false when it never did in that time.
    @MainActor
    func eventually(_ seconds: Double = 30, _ condition: @MainActor () -> Bool) async -> Bool {
        let end = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// What the relay's web page would send: plain HTTP, outside the app.
    ///
    /// The journeys with the QR code and with the web sheet need the browser on the Mac: through this they ask
    /// `POST /v1/me/app-code` for a one-time code. The token is that of another `Phone`, which has signed up before and
    /// lends it. Each call has a `LiveTransport` of its own, so none of this shows up among the requests of the phone
    /// under test.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`, without the slash in front.
    ///   - token: `String?`, the page's own sign-in.
    ///   - json: `[String: String]?`, the fields of a JSON body; nil: no body.
    /// - Returns: `(status: Int, body: Data)`.
    /// - Throws: the `URLError` of the session.
    func web(_ method: String, _ path: String, token: String? = nil, json: [String: String]? = nil) async throws -> (
        status: Int, body: Data
    ) {
        var request = URLRequest(url: Live.base.appending(path: path))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, http) = try await LiveTransport().data(for: request)
        return (http.statusCode, data)
    }

    /// Reads one text field of a JSON object.
    ///
    /// The journeys take the code, and the link a QR code would carry, out of the reply of `POST /v1/me/app-code` with
    /// it. They check its nil as well: a code that is bound to a challenge must come without `link` and without
    /// `qr_svg`.
    ///
    /// - Parameters:
    ///   - data: `Data`, a reply's body.
    ///   - key: `String`.
    /// - Returns: `String?`, nil when the field is missing or no text.
    func jsonText(_ data: Data, _ key: String) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?[key] as? String
    }

    // MARK: - The journeys

    /// The app's journeys, a to i, each on phones and accounts of its own, one after the other.
    @Suite(.serialized, .enabled(if: Live.isOn, "set ASKRELAY_LIVE_URL (ios/Tools/live-test.sh does)"))
    @MainActor
    struct LiveRelayTests {
        // MARK: a. First contact

        /// Two requests without a token, and every part of the screen for a plain http relay without Google and Apple.
        ///
        /// `Phone.connect` leads to `AppModel.connect`, which asks `/healthz` who answers and `/v1/auth/config` what it
        /// offers. In the round through the Rust relay the first answer is its own, and the second one comes from the
        /// Python relay behind it. `watchRoute` stands for SwiftUI here and proves that the step from the welcome
        /// screen to the sign-in screen would really be drawn. The two requests are then read back from the transport,
        /// and neither may carry a token.
        @Test func theSignInScreenShowsWhatTheRelayOffers() async throws {
            let phone = Phone()
            let model = phone.model
            #expect(model.route == .welcome)
            let fired = watchRoute(model)
            await phone.connect()
            let state = try #require(model.signIn, "no sign-in state: \(String(describing: model.notice))")
            #expect(
                fired.isSet && model.route == .signIn && model.notice == nil && model.pendingContact == nil
                    && !model.isConnecting)
            #expect(
                state.relayURL == Live.base && state.name == "Live Relay" && state.kind == "mac"
                    && state.host == "127.0.0.1")
            #expect(state.config == AuthConfig(providers: ["email", "passkey"], googleClientId: nil, signup: "invite"))
            #expect(
                !state.pairingOnly && state.offersEmail && !state.offersApple && !state.offersGoogle
                    && state.challenge == nil)
            // Plain http: the passkey button gives way to its note, and the password field gets its warning.
            #expect(state.isPlainHTTP && !state.offersPasskey && state.passkeyNote != nil && state.httpWarning != nil)
            #expect(
                state.missingProvidersNote != nil && state.pairingNote == nil && state.error == nil && !state.isBusy)
            #expect(
                phone.transport.sent.map { "\($0.method) \($0.path) \($0.status ?? 0)" } == [
                    "GET /healthz 200", "GET /v1/auth/config 200",
                ])
            #expect(phone.transport.sent.allSatisfy { $0.authorization == nil })
            #expect(model.relays.isEmpty && phone.secrets.all.isEmpty)  // nothing is stored before a sign-in
        }

        /// Loopback refuses at once where nothing listens: two tries, a sentence that names host and port, then Retry.
        ///
        /// `AppModel.connect` starts the attempt, and after the first failure `attemptContact` waits for a moment and
        /// tries once more by itself, because on an iPhone the first request can fail while iOS is still asking for the
        /// local network. `Notice.unreachable` chooses the sentence by the error of the system. The attempt then stays
        /// in `pendingContact`, and `retryContact`, which the Retry button on the banner calls, sends exactly one more
        /// request. At the end a text that is no address is refused by `RelayAddress.typed`.
        @Test func aWrongAddressSaysSoAndKeepsTheAttemptForRetry() async throws {
            let phone = Phone()
            let model = phone.model
            // Nothing listens there: the relays are bound to 127.0.0.1.
            await model.connect(to: "127.0.0.2:\(Live.base.port ?? 8000)").value
            let wrong = try #require(URL(string: "http://127.0.0.2:\(Live.base.port ?? 8000)"))
            #expect(model.notice == .unreachable(relay: wrong, reason: .noAnswer))
            #expect(
                model.notice?.text.hasPrefix("127.0.0.2 does not answer on port \(Live.base.port ?? 8000).") == true)
            #expect(model.signIn == nil && model.route == .welcome && model.canRetryContact && !model.isConnecting)
            #expect(phone.transport.sent("GET", "/healthz").count == 2)  // the first try and the one automatic retry
            await model.retryContact().value
            #expect(phone.transport.sent("GET", "/healthz").count == 3 && model.canRetryContact)

            await model.connect(to: "not an address").value
            #expect(model.notice == .invalidAddress)
        }

        /// Something that answers HTTP is recognised by its answer, and there is no Retry for it.
        ///
        /// The script names the photo store, which runs beside the relays and speaks HTTP too. It is asked for
        /// `/healthz` like a relay, and `RelayClient.health` finds no `Health` in what comes back. `AppModel` then
        /// drops the attempt, because another try would bring the same answer. The second half types the real address
        /// with a path behind it and must reach the sign-in screen all the same.
        @Test func anAddressThatIsNotARelaySaysSo() async throws {
            let phone = Phone()
            let model = phone.model
            await model.connect(to: Live.notARelay).value  // the photo store: it answers HTTP, not as a relay
            #expect(model.notice == .notARelay(host: "127.0.0.1"))
            #expect(model.signIn == nil && model.route == .welcome && !model.canRetryContact)
            // The relay's own page is not `/healthz` either: a path typed after the address is dropped, the relay is
            // found.
            await model.connect(to: Live.address + "/v1/nothing").value
            #expect(model.signIn?.relayURL == Live.base && model.notice == nil)
        }

        // MARK: b. Create the account

        /// What the relay has stored, what the phone has stored, and what an invite is good for: one account,
        /// however it is typed.
        ///
        /// First the phone itself refuses a password that is too short, then the relay refuses a code nobody has made,
        /// and only then does `AppModel.signUp` go through. `finishSignIn` keeps the token and opens a session with it,
        /// as the list of requests shows. `refreshAccount` then asks `GET /v1/me`, which must tell the same account as
        /// the sign-up did. Afterwards a second `Phone` tries the spent code, and a new code with an address that is
        /// taken. That last refusal must not use the code up, so the same one makes an account at the end.
        @Test func anInviteFromTheCommandLineMakesTheAccount() async throws {
            let phone = Phone()
            let model = phone.model
            await phone.connect()
            let email = Live.email("ada")
            let password = Live.password()
            let invite = try Live.invite()

            // Refused on the phone, before any request.
            await model.signUp(name: "Ada Lovelace", email: email, password: "short", inviteCode: invite).value
            #expect(
                model.signIn?.error == .weakPassword && phone.transport.sent("POST", "/v1/auth/email/signup").isEmpty)
            // A code nobody issued.
            await model.signUp(name: "Ada Lovelace", email: email, password: password, inviteCode: "AAAAA-AAAAA").value
            #expect(model.signIn?.error == .inviteInvalid && model.route == .signIn && model.signIn?.isBusy == false)

            let fired = watchRoute(model)
            await model.signUp(
                name: "  Ada Lovelace ", email: email.uppercased(), password: password,
                inviteCode: " \(invite.lowercased()) "
            ).value
            #expect(fired.isSet && model.route == .tabs && model.signIn == nil && model.notice == nil)
            let relay = try #require(model.activeRelay)
            #expect(
                model.relays == [relay] && relay.name == "Live Relay" && relay.kind == "mac"
                    && relay.baseURL == Live.base)
            // The token: in the model, and the same one in the secret store under the relay's key.
            let token = try #require(model.tokens[relay.id])
            #expect(phone.secrets.all == [StoredState.tokenKey(for: relay.id): token])
            let account = try #require(model.account)
            #expect(
                token.hasPrefix(account.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") + ".")
                    && token.count == 97)
            #expect(
                account.name == "Ada Lovelace" && account.email == email && account.methods == ["password"]
                    && account.hasPassword)
            #expect(account.passkeys.isEmpty && abs(account.createdAt.date.timeIntervalSinceNow) < 120)
            // The session was opened with the new token.
            #expect(model.status.isOnline && model.provider == "fake" && model.isDemoModel && model.llmNote != nil)
            #expect(
                model.deadlines == [5, 10, 30, 60]
                    && model.profiles == ["5": "fake", "10": "fake", "30": "fake", "60": "fake"])
            #expect(model.sessionID != nil && phone.transport.sent("POST", "/v1/sessions").last?.status == 201)
            #expect(phone.transport.sent("POST", "/v1/sessions").last?.authorization == "Bearer \(token)")
            #expect(model.practicePageURL?.absoluteString == Live.base.absoluteString + "/#t=" + token)
            let signup = try #require(phone.transport.sent("POST", "/v1/auth/email/signup").last)
            #expect(signup.status == 201 && signup.authorization == nil && signup.contentType == "application/json")
            #expect(
                signup.json == [
                    "name": "Ada Lovelace", "email": email, "password": password, "invite_code": invite.lowercased(),
                ])

            // The relay knows the account: GET /v1/me says the same.
            model.account = nil
            await model.refreshAccount().value
            #expect(model.account == account && model.notice == nil)

            // The invite worked once. A sign-up that fails for another reason does not burn its invite.
            let second = Phone()
            let spare = try Live.invite()
            await second.connect()
            await second.model.signUp(
                name: "Eve", email: Live.email("eve"), password: Live.password(), inviteCode: invite
            ).value
            #expect(
                second.model.signIn?.error == .inviteInvalid && second.model.route == .signIn
                    && second.secrets.all.isEmpty)
            await second.model.signUp(name: "Eve", email: email, password: Live.password(), inviteCode: spare).value
            #expect(second.model.signIn?.error == .emailInUse)
            await second.model.signUp(
                name: "Eve", email: Live.email("eve"), password: Live.password(), inviteCode: spare
            ).value
            #expect(second.model.route == .tabs && second.model.account?.name == "Eve")
        }

        // MARK: c. Answer mode

        /// Answer mode on one phone: with and without confirmation, two pages, one lost connection, then three.
        ///
        /// At the end the relay counts five asks: a retry never became a second one.
        ///
        /// The whole way is real: `shutter` and `photoTaken` in the model, `RelayClient.ask` over HTTP, the relay with
        /// its fake model, and the events back into `AskItem.apply`. While the first ask runs, the test watches its
        /// card and sees the answer well before the review: the script makes the fake model wait in between, so a
        /// transport that kept the lines back would be found out. Later `cutNextStreams` breaks the connection after
        /// the answer. When that happens once, `RelayClient.ask` joins the same ask again by itself. When it happens on
        /// every attempt, the card fails but keeps its photo. Then `AppModel.retry` sends the old key, and the answer
        /// is the same as before. The fake model gives its answers in turn, so this shows that it was not called again.
        @Test func aPhotoBecomesAnAnswerAndAReview() async throws {
            let phone = Phone()
            let model = phone.model
            try await phone.signUp("answer")
            let session = try #require(model.sessionID)
            let asksPath = "/v1/sessions/\(session.uuidString.lowercased())/asks"
            // Answer mode keeps the relay's connection to the model warm (its own task: it outlives prepare()).
            #expect(await eventually(5) { phone.transport.sent("POST", "/v1/warm").first?.status == 204 })

            // Confirmation ON (the default): the photo waits for Send.
            #expect(model.settings.confirmBeforeSending && model.capture.phase == .aiming)
            #expect(model.shutter() && model.capture.phase == .capturing)
            await model.photoTaken(Live.photo).value
            #expect(
                model.capture.phase == .reviewing && model.capture.pages == [Live.photo] && model.asks.isEmpty
                    && model.asking == nil)
            try await Task.sleep(for: .milliseconds(300))
            #expect(phone.transport.sent("POST", asksPath).isEmpty)  // nothing left the phone

            let sending = model.sendPages()
            let id = try #require(model.asks.first?.id)
            #expect(
                model.asking == id && model.asks.first?.phase == .waiting && model.capture.phase == .aiming
                    && model.capture.pages.isEmpty)
            // The phases, as a screen would see them: the answer first, the review later, the slot free in between.
            var phases: [AskItem.Phase] = []
            var seenAt: [ContinuousClock.Instant] = []
            var answeredBeforeReview = false
            var freeBeforeReview = false
            _ = await eventually {
                guard let item = model.asks.first(where: { $0.id == id }) else { return true }
                if phases.last != item.phase {
                    phases.append(item.phase)
                    seenAt.append(.now)
                }
                if item.phase == .answered, item.questions.isEmpty {
                    answeredBeforeReview = true
                    if model.asking == nil { freeBeforeReview = true }
                }
                if case .failed = item.phase { return true }
                return item.phase == .done
            }
            await sending.value
            #expect(phases == [.waiting, .answered, .done], "the stream did not arrive event by event")
            #expect(answeredBeforeReview && freeBeforeReview)
            // The script's fake model sends the review 0.8 s after the answer: a transport that handed
            // the whole body over at the end would show both at the same moment.
            if seenAt.count == 3 {
                #expect(seenAt[2] - seenAt[1] > .milliseconds(400), "the answer did not arrive before the review")
            }
            let item = try #require(model.asks.first { $0.id == id })
            #expect(
                item.answers.count == 1 && Live.fakeAnswers.contains(item.answers.first?.answer ?? "")
                    && item.answers.first?.index == 1)
            #expect(
                item.questions.count == 1 && item.questions.first?.answer == item.answers.first?.answer
                    && item.issues.isEmpty)
            #expect(
                item.questions.first?.questionText.isEmpty == false
                    && item.questions.first?.explanation.isEmpty == false)
            #expect(item.model == "fake" && !item.late && !item.timedOut && item.deadline == 10 && item.jpegs.isEmpty)
            #expect((item.ttfaMs ?? 0) >= 150 && (item.clientMs ?? 0) >= 150 && (item.clientMs ?? 0) < 10_000)
            #expect(model.asking == nil && model.notice == nil && model.status.isOnline)
            let first = try #require(phone.transport.sent("POST", asksPath).first)
            #expect(phone.transport.sent("POST", asksPath).count == 1 && first.status == 200)
            #expect(
                first.idempotencyKey == id.uuidString.lowercased()
                    && first.authorization == "Bearer \(phone.token ?? "")")
            #expect(first.contentType?.hasPrefix("multipart/form-data; boundary=") == true)
            #expect(first.field("deadline_s") == "10" && first.field("note") == nil)

            // Confirmation OFF: sent the moment it is taken. The picker says 30 seconds.
            model.settings.confirmBeforeSending = false
            model.settings.deadline = 30
            #expect(model.shutter())
            let direct = model.photoTaken(Live.photo)
            #expect(model.asking != nil && model.asks.count == 2 && model.capture.phase == .aiming)
            await direct.value
            let second = try await phone.finished(try #require(model.asks.first?.id))
            #expect(second.phase == .done && second.deadline == 30 && second.id != id)
            #expect(phone.transport.sent("POST", asksPath).last?.field("deadline_s") == "30")

            // A second page: one ask, two photos, two answers.
            model.settings.confirmBeforeSending = true
            model.settings.deadline = 60
            let both = try await phone.ask(pages: [Live.photo, Live.secondPhoto])
            #expect(
                both.phase == .done && both.answers.map(\.index) == [1, 2] && both.questions.count == 2
                    && both.deadline == 60)
            #expect(both.answers.allSatisfy { Live.fakeAnswers.contains($0.answer) })
            let twoPages = try #require(phone.transport.sent("POST", asksPath).last)
            #expect(twoPages.bodyText.components(separatedBy: "name=\"images\"; filename=").count == 3)

            // The network drops after the answer: the same key is sent again, by itself, and the relay
            // carries on with the same ask.
            model.settings.deadline = 5
            phone.transport.cutNextStreams(1)
            let rejoined = try await phone.ask()
            let attempts = phone.transport.sent("POST", asksPath).filter {
                $0.idempotencyKey == rejoined.id.uuidString.lowercased()
            }
            #expect(
                rejoined.phase == .done && rejoined.questions.count == 1 && attempts.count == 2
                    && attempts.allSatisfy { $0.status == 200 })
            #expect(attempts.first?.body == attempts.last?.body)

            // It drops three times: the ask fails with its photo kept. Retry sends the same key; the
            // relay answers the ask it already has.
            phone.transport.cutNextStreams(3)
            let lost = try await phone.ask()
            guard case .failed = lost.phase else {
                Issue.record("the ask should have failed: \(lost.phase)")
                return
            }
            #expect(
                lost.jpegs == [Live.photo] && model.asking == nil && model.status == .offline && lost.answers.count == 1
            )
            await model.retry(lost.id).value
            let retried = try await phone.finished(lost.id)
            let again = phone.transport.sent("POST", asksPath).filter {
                $0.idempotencyKey == lost.id.uuidString.lowercased()
            }
            #expect(retried.phase == .done && retried.questions.count == 1 && retried.jpegs.isEmpty && again.count == 4)
            #expect(retried.answers == lost.answers && retried.startedAt > lost.startedAt)  // replayed, on a new clock
            #expect(model.status.isOnline && model.asking == nil)

            // What the relay received: five asks (never one per attempt), each with the deadline of the picker.
            await model.loadSession(session).value
            let detail = try #require(
                model.history.details[session],
                "no detail: \(String(describing: model.history.detailFailures[session]))")
            #expect(
                detail.asks.map { $0.questions?.map(\.id) ?? [] }
                    == [item, second, both, rejoined, retried].map { $0.questions.map(\.id) })
            #expect(
                detail.asks.map(\.deadlineS) == [10, 30, 60, 5, 5] && detail.asks.allSatisfy { $0.status == "answered" }
            )
            #expect(detail.asks.map { $0.questions?.count ?? 0 } == [1, 1, 2, 1, 1])
        }

        // MARK: d. History

        /// Two asks found again as a list, as a session, as photos and by search, and not by another account.
        ///
        /// The history is empty at first although a session is open, because the relay only lists sessions in which
        /// something was asked. After two asks `reloadHistory`, `loadSession`, `photo` and `search` read them back.
        /// When the Rust relay stands in front, it answers for the single session itself, and the list, the photos and
        /// the search come from the Python relay. The search is repeated for a while: the Python relay prepares new
        /// questions for it in the background, beside the answers. At the end another account asks for the same things
        /// and gets nothing.
        @Test func historyListsDetailsPhotoAndSearch() async throws {
            let phone = Phone()
            let model = phone.model
            try await phone.signUp("history")
            let session = try #require(model.sessionID)

            // A session that was opened and never used is not history.
            await model.reloadHistory().value
            #expect(
                model.history.isLoaded && !model.history.isLoading && model.history.sessions.isEmpty
                    && model.history.failure == nil)
            #expect(model.history.message == "No questions yet. Your sessions appear here after your first photo.")

            model.settings.confirmBeforeSending = false
            let first = try await phone.ask()
            let second = try await phone.ask(pages: [Live.secondPhoto])
            #expect(first.phase == .done && second.phase == .done)

            await model.reloadHistory().value
            let row = try #require(
                model.history.sessions.first, "no session: \(String(describing: model.history.failure))")
            #expect(
                model.history.sessions.count == 1 && row.id == session && row.deviceLabel == "Live test iPhone"
                    && row.subject == nil)
            #expect(
                row.asks == 2 && row.questions == 2 && row.insideDeadline == 2 && row.endedAt == nil
                    && model.history.message == nil)
            #expect(
                (row.p50TtfaMs ?? 0) >= 150 && row.p50OverheadMs != nil
                    && abs(row.startedAt.date.timeIntervalSinceNow) < 300)

            await model.loadSession(session).value
            let detail = try #require(
                model.history.details[session],
                "no detail: \(String(describing: model.history.detailFailures[session]))")
            #expect(
                detail.session.id == session && detail.session.deviceLabel == "Live test iPhone"
                    && detail.session.endedAt == nil)
            #expect(detail.session.startedAt == row.startedAt && detail.session.locale?.isEmpty == false)
            #expect(
                detail.asks.count == 2
                    && detail.asks.allSatisfy { $0.status == "answered" && $0.deadlineS == 10 && $0.model == "fake" })
            #expect(
                detail.asks.allSatisfy {
                    ($0.createdAt?.date.timeIntervalSinceNow ?? -1000) > -300 && $0.ttfaMs != nil && $0.totalMs != nil
                })
            // Oldest first, as the stream gave them.
            #expect(detail.asks.map { $0.questions ?? [] } == [first.questions, second.questions])

            // The photo of a question is the photo that was sent (the first page of its ask).
            let question = try #require(first.questions.first)
            let other = try #require(second.questions.first)
            #expect(await model.photo(for: question.id) == Live.photo)
            #expect(await model.photo(for: other.id) == Live.secondPhoto)
            #expect(await model.photo(for: UUID()) == nil)

            // Search: the question's own words find it, once the relay has embedded it.
            var found = false
            for _ in 0..<100 where !found {
                await model.search("  \(question.questionText) ").value
                found = model.history.hits.contains { $0.id == question.id }
                if !found { try await Task.sleep(for: .milliseconds(200)) }
            }
            let hit = try #require(
                model.history.hits.first, "nothing found: \(String(describing: model.history.searchFailure))")
            #expect(
                found && hit.id == question.id && hit.questionText == question.questionText
                    && hit.answer == question.answer)
            #expect(
                hit.kind == question.kind && hit.lang == question.lang && hit.explanation == question.explanation
                    && hit.similarity > 0.9)
            #expect(
                model.history.query == question.questionText && model.history.hasSearched && !model.history.isSearching)
            #expect(
                model.history.searchMessage == nil && hit.review.id == question.id
                    && hit.review.questionText == question.questionText)
            #expect(abs(hit.createdAt.date.timeIntervalSinceNow) < 300)
            await model.search("").value
            #expect(model.history.hits.isEmpty && !model.history.hasSearched)

            // Another account sees none of it.
            let stranger = Phone()
            try await stranger.signUp("stranger")
            await stranger.model.reloadHistory().value
            await stranger.model.loadSession(session).value
            await stranger.model.search(question.questionText).value
            #expect(stranger.model.history.sessions.isEmpty && stranger.model.history.details[session] == nil)
            #expect(
                stranger.model.history.detailFailures[session] == .relay("unknown session (404)")
                    && stranger.model.history.hits.isEmpty)
            #expect(await stranger.model.photo(for: question.id) == nil)
        }

        // MARK: e. The account

        /// One account and the life of its tokens: replaced with the password, removed at sign-out, dead on a
        /// second phone after "sign out everywhere".
        ///
        /// Five wrong passwords come at the end of the test: after them the account is locked for 15 minutes.
        ///
        /// The critical moment is the ask right after the change of the password. Its token has just been made by the
        /// Python relay, while the Rust relay may still hold a copy of the user from before. `Users.recheck` reads the
        /// user once more before the token is refused, so the ask is answered at once and without a 401. After signing
        /// out and in again the phone has the very same token, because a token only depends on the user and its
        /// version. `signOutEverywhere` raises that version, and the second phone finds out at its next call:
        /// `authorized` asks `GET /v1/me`, gets a 401 there too and ends the sign-in.
        @Test func theAccountIsRenamedGetsANewPasswordAndIsSignedOutAndIn() async throws {
            let phone = Phone()
            let model = phone.model
            let (email, password) = try await phone.signUp("account")
            let relay = try #require(model.activeRelay)
            let firstToken = try #require(phone.token)
            let id = try #require(model.account?.id)

            await model.rename(to: "  Countess Ada ").value
            #expect(model.account?.name == "Countess Ada" && model.account?.id == id && model.notice == nil)
            await model.rename(to: " ").value
            #expect(model.notice == .refused(.invalidName))

            // Change the password: the wrong current one first.
            let newPassword = Live.password()
            await model.changePassword(current: "not the password", new: newPassword).value
            #expect(model.notice == .refused(.wrongPassword) && phone.token == firstToken)
            await model.changePassword(current: password, new: "short").value
            #expect(model.notice == .refused(.weakPassword))
            await model.changePassword(current: password, new: newPassword).value
            let secondToken = try #require(phone.token)
            #expect(
                model.notice == nil && secondToken != firstToken && phone.storedToken == secondToken
                    && model.route == .tabs)
            #expect(model.account?.name == "Countess Ada" && model.account?.id == id)
            // The very next ask goes out with the new token and is answered at once: the relay that
            // answers asks does not wait for its cached copy of the user to grow old.
            let mark = phone.transport.sent.count
            model.settings.confirmBeforeSending = false
            let item = try await phone.ask()
            let after = phone.transport.sent.dropFirst(mark)
            #expect(item.phase == .done && item.answers.count == 1)
            #expect(
                after.filter { $0.path.hasSuffix("/asks") }.map(\.status) == [200]
                    && after.allSatisfy { $0.status != 401 })
            #expect(
                after.allSatisfy { $0.authorization == "Bearer \(secondToken)" }
                    && !after.contains { $0.path == "/v1/me" })

            // Sign out, on this phone only.
            let fired = watchRoute(model)
            model.signOut()
            #expect(
                fired.isSet && model.route == .signIn && phone.secrets.all.isEmpty && model.tokens.isEmpty
                    && model.account == nil)
            #expect(
                model.relays == [relay] && model.signIn?.relayURL == Live.base && model.signIn?.config == nil
                    && model.asks.isEmpty)
            await model.signInAppeared().value
            #expect(model.signIn?.config?.providers == ["email", "passkey"] && model.signIn?.error == nil)

            // Sign in with the email: the old password no longer works, the new one does.
            await model.signInWithEmail(email, password: password).value
            #expect(model.signIn?.error == .wrongCredentials && model.route == .signIn && model.signIn?.isBusy == false)
            await model.signInWithEmail("  \(email.uppercased()) ", password: newPassword).value
            #expect(
                model.route == .tabs && model.account?.id == id && model.account?.name == "Countess Ada"
                    && model.relays == [relay])
            #expect(phone.token == secondToken && phone.storedToken == secondToken)  // the same version: the same token

            // A second phone on the same account, then "sign out everywhere" on the first.
            let other = Phone()
            await other.connect()
            await other.model.signInWithEmail(email, password: newPassword).value
            #expect(other.model.route == .tabs && other.token == secondToken)
            await model.signOutEverywhere().value
            #expect(model.route == .signIn && phone.secrets.all.isEmpty && model.notice == nil && model.account == nil)
            #expect(phone.transport.sent("POST", "/v1/me/tokens/rotate").last?.status == 200)
            // The other phone learns it at its next call: its token is gone, the notice says why.
            let otherFired = watchRoute(other.model)
            await other.model.reloadHistory().value
            #expect(otherFired.isSet && other.model.route == .signIn && other.secrets.all.isEmpty)
            #expect(other.model.notice == .signedOut(relay: "Live Relay"))
            #expect(other.transport.sent("GET", "/v1/me").last?.status == 401)

            // Wrong passwords: the fifth failure in a row is still "wrong", the next attempt is told to wait.
            await model.signInAppeared().value
            for _ in 0..<4 {  // one failure was counted above, and the good sign-in after it cleared the count
                await model.signInWithEmail(email, password: "a wrong password").value
                #expect(model.signIn?.error == .wrongCredentials)
            }
            await model.signInWithEmail(email, password: "a wrong password").value
            #expect(model.signIn?.error == .wrongCredentials)
            await model.signInWithEmail(email, password: "a wrong password").value
            #expect(model.signIn?.error == .tooManyAttempts(minutes: 15))
            #expect(
                model.signIn?.error?.text
                    == "Too many wrong attempts. Try again in 15 minutes, or reset the password with a code from the Mac."
            )
            await model.signInWithEmail(email, password: newPassword).value  // even the right one waits now
            #expect(model.signIn?.error == .tooManyAttempts(minutes: 15) && model.route == .signIn)
        }

        /// From the printed link to an answered ask, on a phone that has never seen the relay. The code works once.
        ///
        /// Before the tests the script has created this account and run `app.account reset` for it. The test builds the
        /// link that this command prints and gives it to `AppModel.handle`, as iOS does when somebody scans the code.
        /// Nothing leaves the phone until `confirmPendingLink` has said yes; then the form for a new password is there,
        /// already filled in. A wrong code is refused, and the right one is accepted although it is typed in small
        /// letters and with a space for the dash. Another phone then finds the code spent and the new password valid.
        @Test func aResetCodeFromTheCommandLineSetsANewPassword() async throws {
            let phone = Phone()
            let model = phone.model
            let relayField = Live.base.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            let emailField = Live.resetEmail.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            // The link `app.account reset` prints, opened on a phone that has never seen this relay.
            let link = try #require(
                URL(string: "askrelay://account?url=\(relayField)&reset=\(Live.resetCode)&email=\(emailField)"))
            model.handle(link: link)
            #expect(model.pendingLink?.host == "127.0.0.1" && phone.transport.sent.isEmpty)
            #expect(model.pendingLink?.question == "Connect to 127.0.0.1? Only continue if this is your own relay.")
            await model.confirmPendingLink().value
            let state = try #require(model.signIn, "no sign-in state: \(String(describing: model.notice))")
            #expect(state.mode == .resetPassword && state.email == Live.resetEmail && state.resetCode == Live.resetCode)
            #expect(state.config != nil && model.route == .signIn)

            let password = Live.password()
            await model.resetPassword(email: state.email, code: "AAAAA-AAAAA", newPassword: password).value
            #expect(model.signIn?.error == .resetCodeInvalid(email: Live.resetEmail))
            await model.resetPassword(
                email: state.email, code: state.resetCode.lowercased().replacingOccurrences(of: "-", with: " "),
                newPassword: password
            ).value
            #expect(
                model.route == .tabs && model.account?.email == Live.resetEmail && model.account?.name == "Forgot It")
            #expect(phone.storedToken != nil && phone.storedToken == phone.token)
            // The new token opens the ask path at once.
            model.settings.confirmBeforeSending = false
            let afterwards = try await phone.ask()
            #expect(afterwards.phase == .done)

            // The code worked once; the new password signs in.
            let other = Phone()
            await other.connect()
            await other.model.resetPassword(email: Live.resetEmail, code: Live.resetCode, newPassword: Live.password())
                .value
            #expect(other.model.signIn?.error == .resetCodeInvalid(email: Live.resetEmail))
            await other.model.signInWithEmail(Live.resetEmail, password: password).value
            #expect(other.model.route == .tabs && other.token == phone.token)
        }

        // MARK: f. The QR code of "Connect an iPhone"

        /// The page's side is a request of our own, the phone's side is the app: one code, one sign-in, then refusals.
        ///
        /// One `Phone` stands for the browser on the Mac and lends its token to `web`, which asks for the code as the
        /// page does. The link then reaches a phone that does not know the relay: it waits in `pendingLink`, and no
        /// request leaves before `confirmPendingLink`. The first one after that is `POST /v1/auth/exchange`, with the
        /// code and without a token, and `finishSignIn` does the rest. Opened a second time, the same link is refused
        /// on a new phone and on the one that is signed in, which stays signed in.
        @Test func theLinkOfAQRCodeSignsInOnceAndOnlyAfterTheUsersYes() async throws {
            let mac = Phone()  // stands for the browser on the Mac: it only lends its token
            try await mac.signUp("qr")
            let token = try #require(mac.token)
            let account = try #require(mac.model.account)

            // What the page does for "Connect an iPhone": route 19 (BUILD_PLAN §6.5) without a challenge.
            let reply = try await web("POST", "v1/me/app-code", token: token)
            let text = try #require(jsonText(reply.body, "link"))
            #expect(
                reply.status == 201
                    && text.hasPrefix("askrelay://account?url=http%3A%2F%2F127.0.0.1%3A\(Live.base.port ?? 0)&code="))
            let link = try #require(URL(string: text))

            let phone = Phone()
            let model = phone.model
            model.handle(link: link)
            #expect(model.pendingLink?.host == "127.0.0.1" && model.route == .welcome && phone.transport.sent.isEmpty)
            let fired = watchRoute(model)
            await model.confirmPendingLink().value
            #expect(
                fired.isSet && model.route == .tabs && model.notice == nil && model.pendingLink == nil
                    && model.pendingContact == nil)
            #expect(model.account == account && phone.token == token && phone.storedToken == token)
            #expect(
                model.activeRelay?.baseURL == Live.base && model.activeRelay?.name == "Live Relay"
                    && model.activeRelay?.kind == "mac")
            #expect(
                phone.transport.sent.first.map { "\($0.method) \($0.path) \($0.status ?? 0)" }
                    == "POST /v1/auth/exchange 200")
            #expect(
                phone.transport.sent.first?.json?.keys.sorted() == ["code"]
                    && phone.transport.sent.first?.authorization == nil)
            model.settings.confirmBeforeSending = false
            let afterwards = try await phone.ask()
            #expect(afterwards.phase == .done)

            // The same link a second time, on a phone that has never seen the relay: asked, then refused.
            let late = Phone()
            late.model.handle(link: link)
            #expect(late.model.pendingLink != nil)
            await late.model.confirmPendingLink().value
            #expect(
                late.model.notice == .codeExpired && late.model.route == .welcome && late.model.relays.isEmpty
                    && late.secrets.all.isEmpty)
            #expect(
                late.model.notice?.text
                    == "This code has expired or was already used. On the Mac's page choose Connect an iPhone again and scan the new code."
            )
            #expect(!late.model.canRetryContact)

            // And on the phone that is signed in there: no question this time, the same refusal, still signed in.
            await model.handle(link: link).value
            #expect(
                model.pendingLink == nil && model.notice == .codeExpired && model.route == .tabs && phone.token == token
            )

            // A user made without an email (`app.pair`) is not needed here: a second code for the same account works
            // again.
            let again = try await web("POST", "v1/me/app-code", token: token)
            let freshText = try #require(jsonText(again.body, "link"))
            let fresh = try #require(URL(string: freshText))
            late.model.handle(link: fresh)
            await late.model.confirmPendingLink().value
            #expect(late.model.route == .tabs && late.model.account?.id == account.id)
        }

        // MARK: g. The passkey sheet's app half

        /// Four ways back from the sheet: a foreign `state`, closed by the user, a code for another challenge, and
        /// the right one, which works once.
        ///
        /// On an iPhone the system would show the relay's page in a sheet; here the inner function `page` plays the
        /// sheet and the page in one. `AppModel.signInOnPage` opens it, waits for the address it comes back with, and
        /// lets `PageSignIn.reply` check the `state` first. A foreign `state` therefore costs no request, while the
        /// code for another challenge is refused by the relay, because the verifier of this attempt does not fit it.
        /// After the real sign-in the same code is offered once more with a good `state`, and the relay knows that it
        /// was used.
        @Test func theWebSheetHandsBackACodeThatSignsIn() async throws {
            let mac = Phone()  // the browser: signed in on the relay's page (with a passkey, there)
            try await mac.signUp("sheet")
            let token = try #require(mac.token)
            let account = try #require(mac.model.account)

            /// The page's part: read the challenge and the state the app opened it with, ask the relay for a code
            /// bound to that challenge, come back to the app.
            ///
            /// `AppModel.signInOnPage` calls it through its closure, while the sign-in screen is busy. It asks the
            /// relay for the code through `web`, with the token of the account that is signed in on the page. The two
            /// optional parameters let the test play a page that answers for somebody else. Its result goes to
            /// `PageSignIn.reply`, and from there the code goes to `RelayClient.exchange`.
            ///
            /// - Parameters:
            ///   - url: `URL`, where the app opened the sheet.
            ///   - scheme: `String`, what the sheet waits for.
            ///   - state: `String?`, sent back in place of the app's own.
            ///   - challenge: `String?`, the code is bound to it in place of the app's own.
            /// - Returns: `URL`, the `askrelay://auth` address the sheet closes with.
            /// - Throws: when the address or the relay's reply is not as expected, which fails the test.
            @MainActor func page(_ url: URL, _ scheme: String, state: String? = nil, challenge: String? = nil)
                async throws -> URL
            {
                #expect(
                    scheme == "askrelay" && url.absoluteString.hasPrefix(Live.base.absoluteString + "/#app_challenge="))
                let fields = try #require(queryFields(of: "?" + (url.fragment ?? "")))
                let appChallenge = try #require(fields["app_challenge"])
                let appState = try #require(fields["app_state"])
                #expect(appChallenge.count == 43 && appState.count >= 20 && fields.count == 2)
                let reply = try await web(
                    "POST", "v1/me/app-code", token: token, json: ["challenge": challenge ?? appChallenge])
                let code = try #require(jsonText(reply.body, "code"))
                #expect(
                    reply.status == 201 && jsonText(reply.body, "link") == nil && jsonText(reply.body, "qr_svg") == nil)
                return try #require(URL(string: "askrelay://auth?code=\(code)&state=\(state ?? appState)"))
            }

            let phone = Phone()
            let model = phone.model
            await phone.connect()
            let used = Locked<URL?>(nil)

            // The page comes back with another state: nothing is exchanged.
            await model.signInOnPage { url, scheme in
                try await page(url, scheme, state: "someone-elses-state-000000")
            }.value
            #expect(model.signIn?.error == .pageFailed && model.route == .signIn && model.signIn?.isBusy == false)
            #expect(phone.transport.sent("POST", "/v1/auth/exchange").isEmpty)

            // The user closes the sheet: no error, no notice.
            await model.signInOnPage { _, _ in throw CancellationError() }.value
            #expect(
                model.signIn?.error == nil && model.notice == nil && model.signIn?.isBusy == false
                    && model.route == .signIn)

            // A code made for another challenge (another app's sheet): the verifier does not fit.
            await model.signInOnPage { url, scheme in
                try await page(url, scheme, challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
            }.value
            #expect(model.signIn?.error == .pageCodeInvalid && model.route == .signIn)
            #expect(phone.transport.sent("POST", "/v1/auth/exchange").last?.status == 403)

            // The real thing.
            let fired = watchRoute(model)
            await model.signInOnPage { url, scheme in
                let callback = try await page(url, scheme)
                used.value = callback
                return callback
            }.value
            #expect(
                fired.isSet && model.route == .tabs && model.account == account && phone.token == token
                    && phone.storedToken == token)
            let exchange = try #require(phone.transport.sent("POST", "/v1/auth/exchange").last)
            #expect(
                exchange.status == 200 && exchange.json?.keys.sorted() == ["code", "verifier"]
                    && exchange.authorization == nil)
            model.settings.confirmBeforeSending = false
            let afterwards = try await phone.ask()
            #expect(afterwards.phase == .done)

            // The same code again, in a new attempt (its own state, so the app does send it): used.
            let other = Phone()
            await other.connect()
            await other.model.signInOnPage { url, _ in
                let state = try #require(queryFields(of: "?" + (url.fragment ?? ""))?["app_state"])
                let code = try #require(queryFields(of: used.value?.absoluteString ?? "")?["code"])
                return try #require(URL(string: "askrelay://auth?code=\(code)&state=\(state)"))
            }.value
            #expect(
                other.model.signIn?.error == .pageCodeInvalid && other.model.route == .signIn
                    && other.secrets.all.isEmpty)
            #expect(other.model.signIn?.error?.text == "The sign-in took too long. Try again.")
            // `handle(link:)` leaves the sheet's links alone.
            await other.model.handle(link: try #require(used.value)).value
            #expect(other.model.notice == nil && other.model.pendingLink == nil && other.model.route == .signIn)
        }

        // MARK: h. LLM settings

        /// As sent and as stored: the subject with the session, language and instruction in the note. The script
        /// checks the notes in the database too.
        ///
        /// `setSubject` forgets the open session, so the next ask opens a new one that carries the subject.
        /// `AskNote.compose` writes the note from the language and the instruction, and the test compares it word for
        /// word with what has left the phone. An instruction that begins with `fake:` is the dangerous one: at the
        /// start of a note it would steer the fake model, so the sentence of the task must stand before it. If it got
        /// through, the answer would take half a minute. A second model on the same settings stands for the next launch
        /// of the app and still knows the subject.
        @Test func theSubjectTheLanguageAndTheInstructionReachTheRelay() async throws {
            let phone = Phone()
            let model = phone.model
            try await phone.signUp("llm")
            let firstSession = try #require(model.sessionID)
            #expect(phone.transport.sent("POST", "/v1/sessions").last?.json?["subject"] == nil)
            #expect(
                model.isDemoModel && model.usesSubject && model.llmNote?.contains("demo model") == true)
            model.settings.confirmBeforeSending = false

            // A new subject opens a new session that carries it; the same subject again costs nothing.
            let subject = "Chemistry, \(Live.tag)"
            model.setSubject("  \(subject) ")
            model.settings.explanationLanguage = .french
            model.setInstruction("\(Live.tag): one word only.")
            #expect(model.settings.subject == subject && model.sessionID == nil)
            let asked = try await phone.ask()
            let session = try #require(model.sessionID)
            #expect(
                asked.phase == .done && session != firstSession
                    && phone.transport.sent("POST", "/v1/sessions").count == 2)
            #expect(phone.transport.sent("POST", "/v1/sessions").last?.json?["subject"] == subject)
            model.setSubject(subject)
            #expect(model.sessionID == session)
            let note =
                "Answer the question(s) in the photo. Write the explanations in French. \(Live.tag): one word only."
            #expect(
                asked.note == note && phone.transport.sent.last { $0.path.hasSuffix("/asks") }?.field("note") == note)
            // The relay stored the subject with the session.
            await model.loadSession(session).value
            #expect(
                model.history.details[session]?.session.subject == subject
                    && model.history.details[session]?.asks.count == 1)
            await model.reloadHistory().value
            #expect(model.history.sessions.map(\.subject) == [subject])

            // An instruction that looks like a directive for the relay's fake model ("fake:ttfa=30"
            // would hold the answer back for 30 seconds) is never at the start of the note.
            model.settings.explanationLanguage = .question
            model.setInstruction("fake:ttfa=30 \(Live.tag)")
            let started = ContinuousClock.now
            let quick = try await phone.ask()
            #expect(quick.note == "Answer the question(s) in the photo. fake:ttfa=30 \(Live.tag)")
            #expect(
                quick.phase == .done && !quick.late && !quick.timedOut && ContinuousClock.now - started < .seconds(15))

            // Nothing to say: no note at all, the relay uses its own sentence.
            model.setInstruction("   ")
            let plain = try await phone.ask()
            #expect(plain.note == nil && plain.phase == .done)
            let notes = phone.transport.sent.filter { $0.path.hasSuffix("/asks") }.map { $0.field("note") }
            #expect(notes == [note, "Answer the question(s) in the photo. fake:ttfa=30 \(Live.tag)", nil])
            #expect(notes.allSatisfy { $0?.hasPrefix("fake:") != true })
            // The settings outlive the app: a model started on the same defaults has them.
            let relaunched = AppModel(environment: model.environment)
            #expect(
                relaunched.settings.subject == subject && relaunched.settings.instruction.isEmpty
                    && relaunched.route == .tabs)
        }

        // MARK: i. Deleting the account

        /// Afterwards the token, the password, the sessions and the photos are refused or gone, and a second phone
        /// learns it at its next call.
        ///
        /// One ask with its photo comes first, so that there is something to delete, and a second phone signs in to the
        /// same account. `AppModel.deleteAccount` is refused without the password and with a wrong one. The right one
        /// succeeds, and `remove` takes the relay off the phone. The old token is then tried with a `RelayClient` of
        /// its own: the Python relay refuses it at once, and the Rust relay, which may remember the user for a little
        /// longer, finds no session behind it. When the tests are over, the script looks into the database and wants no
        /// user with this address.
        @Test func deletingTheAccountForgetsItOnTheRelayAndTheRelayOnThePhone() async throws {
            let phone = Phone()
            let model = phone.model
            let (email, password) = try await phone.signUp("deleted")
            model.settings.confirmBeforeSending = false
            let item = try await phone.ask()
            let question = try #require(item.questions.first)
            let session = try #require(model.sessionID)
            let token = try #require(phone.token)
            #expect(await model.photo(for: question.id) == Live.photo)
            let other = Phone()  // a second phone signed in to the same account
            await other.connect()
            await other.model.signInWithEmail(email, password: password).value
            #expect(other.model.route == .tabs && other.token == token)

            // Without the password, and with a wrong one: refused, nothing changes.
            await model.deleteAccount().value
            #expect(model.notice == .refused(.wrongPassword) && model.route == .tabs && phone.token == token)
            await model.deleteAccount(currentPassword: "not the password").value
            #expect(model.notice == .refused(.wrongPassword) && model.relays.count == 1 && model.account != nil)

            let fired = watchRoute(model)
            await model.deleteAccount(currentPassword: password).value
            #expect(phone.transport.sent("POST", "/v1/me/delete").map(\.status) == [403, 403, 204])
            // The phone forgets the relay…
            #expect(
                fired.isSet && model.route == .welcome && model.relays.isEmpty && model.tokens.isEmpty
                    && phone.secrets.all.isEmpty)
            #expect(
                model.account == nil && model.notice == nil && model.asks.isEmpty && model.activeRelay == nil
                    && model.signIn == nil)
            // …and the relay forgets the account: its token, its password, its sessions, its photos.
            let old = RelayClient(baseURL: Live.base, token: token, transport: LiveTransport())
            await #expect(throws: RelayError.http(401, "missing or invalid token")) { try await old.me() }
            await #expect(throws: RelayError.http(401, "missing or invalid token")) { try await old.sessions() }
            await #expect(throws: RelayError.http(401, "missing or invalid token")) {
                try await old.questionImage(question.id)
            }
            // The Rust relay keeps its copy of the user for up to 30 seconds (BUILD_PLAN §6.5): until
            // then the route it answers itself knows the token and finds nothing behind it.
            var gone: RelayError?
            do {
                _ = try await old.sessionDetail(session)
            } catch let error as RelayError {
                gone = error
            }
            #expect(
                gone == .http(401, "missing or invalid token")
                    || (Live.kind == "rust" && gone == .http(404, "unknown session")))
            // The other phone learns it at its next call.
            await other.model.reloadHistory().value
            #expect(
                other.model.route == .signIn && other.secrets.all.isEmpty
                    && other.model.notice == .signedOut(relay: "Live Relay"))
            let again = Phone()
            await again.connect()
            await again.model.signInWithEmail(email, password: password).value
            #expect(again.model.signIn?.error == .wrongCredentials && again.model.route == .signIn)
        }
    }
#endif
