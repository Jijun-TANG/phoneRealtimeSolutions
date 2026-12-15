//  DirectModeTests.swift — direct mode from the app model's request to the model's answer, all inside the app: the
//  transport, the engine behind it and the settings it reads. The switch itself is in AppModelDirectTests. Xcode only.

import Foundation
import Testing

@testable import AskRelay

/// What the app sends to `RelayProfile.direct`, and what comes back. No real model is called.
struct DirectModeTests {
    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
    private static let demo = ModelSettings(llm: LLMSettings(provider: "fake"), apiKey: "")

    /// A client of the engine in the app, as `AppModel.client` makes one in direct mode.
    ///
    /// - Parameter transport: `DirectTransport`.
    /// - Returns: `RelayClient`.
    private func client(_ transport: DirectTransport) -> RelayClient {
        RelayClient(
            baseURL: RelayProfile.direct.baseURL, token: RelayProfile.directToken, transport: transport)
    }

    /// The whole ask without a relay, through the same client and the same events as with one. Nothing leaves the app:
    /// the demo model makes no call.
    ///
    /// The answer is handed over while the model still writes: the demo model leaves 60 ms between it and the review.
    @Test func anAskIsAnsweredInsideTheAppAndTheAnswerComesFirst() async throws {
        let network = FakeTransport()
        let phone = client(DirectTransport(network: network) { Self.demo })
        #expect(try await phone.health().health.kind == "direct")
        let session = try await phone.createSession(deviceLabel: "iPhone", subject: nil, locale: "fr_FR")
        #expect(session.provider == "fake" && session.deadlines == [5, 10, 30, 60])

        var names: [String] = []
        var answered: ContinuousClock.Instant?
        var done: (result: AskResult, at: ContinuousClock.Instant)?
        for try await event in phone.ask(
            sessionID: session.sessionId, jpegs: [Self.jpeg], deadline: 10, key: UUID(), prepMs: 0)
        {
            switch event {
            case .accepted: names.append("accepted")
            case .timeout: names.append("timeout")
            case .answer(let payload):
                names.append("answer")
                answered = .now
                #expect(payload.answers.map(\.answer) == ["B"] && !payload.late)
            case .review(let payload):
                names.append("review")
                #expect(payload.questions.first?.answerText == "Canberra")
            case .done(let result):
                names.append("done")
                done = (result, .now)
            }
        }
        #expect(names == ["accepted", "answer", "review", "done"])
        #expect(done?.result.status == "answered" && done?.result.photosStored == nil)
        #expect(try #require(done).at - #require(answered) > .milliseconds(30))
        #expect(network.requests.isEmpty)
    }

    /// Only the address decides: the saved relays are reached over the network as before, whole replies and streams.
    @MainActor @Test func everyOtherAddressGoesToTheNetwork() async throws {
        let network = FakeTransport()
        network.on("GET", "/healthz", .json(Bench.health))
        network.on("POST", Bench.asksPath, .stream(Samples.askStreamLines))
        let transport = DirectTransport(network: network) { Self.demo }
        let mac = RelayClient(baseURL: Bench.mac, token: "tok-1", transport: transport)
        #expect(try await mac.health().health.name == "Studio")
        let session = try #require(UUID(uuidString: Bench.sessionID))
        var events = 0
        for try await _ in mac.ask(sessionID: session, jpegs: [Self.jpeg], deadline: 10, key: UUID(), prepMs: 0) {
            events += 1
        }
        #expect(events >= 4 && network.requests.count == 2)
    }

    /// The user's first minutes with the mode: no key yet, a card that says so, a provider chosen, Try again.
    ///
    /// The engine reads the settings at each request, so nobody has to tell it that they changed.
    @MainActor @Test func withoutAKeyTheCardSaysSoAndTryAgainUsesTheNewSettings() async throws {
        let scratch = ScratchDefaults()
        let chosen = Locked(ModelSettings(llm: LLMSettings(), apiKey: ""))
        let network = FakeTransport()
        let model = AppModel(
            environment: AppEnvironment(
                transport: DirectTransport(network: network) { chosen.value }, secrets: MemorySecrets(),
                defaults: scratch.defaults, deviceLabel: "iPhone", speak: { _ in }))
        await model.answerDirectly(true).value
        #expect(model.status.isOnline && model.provider == "anthropic")
        #expect(model.profiles["5"] == "claude-haiku-5-5@off")
        await model.ask(jpegs: [Self.jpeg], tapped: .now).value
        let card = try #require(model.asks.first)
        #expect(card.phase == .failed(LLMClient.missingKey) && card.jpegs == [Self.jpeg])

        chosen.value = Self.demo
        model.modelSettingsChanged()
        await model.retry(card.id).value
        #expect(model.asks.count == 1 && model.asks.first?.phase == .done && model.isDemoModel)
        await model.reloadHistory().value
        model.pause()
        #expect(model.history.current?.asks.first?.questions?.first?.answer == "B")
        #expect(network.requests.isEmpty)
    }

    /// The mistake most people will make first. The provider's own words for it are a piece of JSON.
    @Test func aKeyTheProviderRefusesIsSaidInWords() async throws {
        let (provider, address) = try await RelayServerTests.listen { _, responder in
            responder.send(status: 401, detail: "invalid x-api-key")
        }
        defer { provider.stop() }
        let llm = LLMSettings(provider: "openai", baseURL: address.absoluteString, model: "any")
        let phone = client(DirectTransport(network: FakeTransport()) { ModelSettings(llm: llm, apiKey: "typo") })
        let session = try await phone.createSession(deviceLabel: "iPhone", subject: nil, locale: "fr_FR").sessionId
        var result: AskResult?
        for try await event in phone.ask(sessionID: session, jpegs: [Self.jpeg], deadline: 5, key: UUID(), prepMs: 0) {
            if case .done(let done) = event { result = done }
        }
        #expect(result?.status == "failed" && result?.issues == [LLMClient.refusedKey])
    }

    /// Nothing on this device shows an old question again, so none is kept: no photo, no history file.
    @Test func nothingOfAnAskIsWrittenToThisDevice() async throws {
        /// Lists what Relay mode keeps its history in, the only place the engine knows.
        ///
        /// - Returns: `[String: Date]`, each file with its last change.
        func kept() -> [String: Date] {
            let folder = URL.applicationSupportDirectory.appending(path: "relay", directoryHint: .isDirectory)
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects ?? []
            return Dictionary(
                uniqueKeysWithValues: files.compactMap { $0 as? URL }.map { file in
                    let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                    return (file.path, values?.contentModificationDate ?? .distantPast)
                })
        }
        let before = kept()
        let phone = client(DirectTransport(network: FakeTransport()) { Self.demo })
        let session = try await phone.createSession(deviceLabel: "iPhone", subject: nil, locale: "fr_FR").sessionId
        for try await _ in phone.ask(sessionID: session, jpegs: [Self.jpeg], deadline: 5, key: UUID(), prepMs: 0) {}
        #expect(try await phone.sessionDetail(session).asks.count == 1)
        #expect(kept() == before)
    }

    /// The first question must not pay for the connection to the provider: the warm-up opens it, with a free request.
    /// The app sends one every 25 s, a class on an iPad many more: the provider hears of one in twenty seconds, and at
    /// once when the key has changed. A key is pasted: the line break that comes with it is not part of it.
    @Test func theWarmUpOpensTheConnectionToTheProvider() async throws {
        let heard = Locked<[String]>([])
        let (provider, address) = try await RelayServerTests.listen { request, responder in
            heard.value.append("\(request.method) \(request.path) \(request.headers["authorization"] ?? "no key")")
            responder.send(status: 200, json: Data("{}".utf8))
        }
        defer { provider.stop() }
        let llm = LLMSettings(provider: "openai", baseURL: address.absoluteString + "/v1", model: "any")
        let chosen = Locked(ModelSettings(llm: llm, apiKey: " key-1\n"))
        let phone = client(DirectTransport(network: FakeTransport()) { chosen.value })
        await phone.warm()
        await phone.warm()
        chosen.value.apiKey = "key-2"
        await phone.warm()
        for _ in 0..<500 where heard.value.count < 2 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(heard.value.sorted() == ["GET /v1/models Bearer key-1", "GET /v1/models Bearer key-2"])
    }

    /// Relay mode and direct mode share one provider and one key, where Relay mode has always kept them.
    @Test func theSettingsAreKeptWhereRelayModeKeepsThem() {
        let scratch = ScratchDefaults()
        let secrets = MemorySecrets()
        #expect(ModelSettings.load(defaults: scratch.defaults, secrets: secrets) == ModelSettings())
        let settings = ModelSettings(llm: LLMSettings(provider: "openai", model: "any"), apiKey: "sk-1")
        settings.save(defaults: scratch.defaults, secrets: secrets)
        #expect(secrets.all == ["relay-mode.api-key": "sk-1"])
        #expect(scratch.defaults.data(forKey: "relay.settings") != nil)
        let again = ModelSettings.load(defaults: scratch.defaults, secrets: secrets)
        #expect(again == settings)
    }
}
