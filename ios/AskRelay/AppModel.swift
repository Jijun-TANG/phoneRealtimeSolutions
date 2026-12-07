//  AppModel.swift — app state: the saved relays, the session, and the asks on screen.

import Foundation
import Observation
import UIKit

/// One tap of Ask, as shown on screen.
struct AskItem: Identifiable {
    enum Phase: Equatable {
        case waiting  // no answer yet
        case answered  // answer shown, review still streaming
        case done
        case failed(String)
    }

    let id: UUID  // also the Idempotency-Key
    let startedAt: Date  // the tap, for the countdown
    let deadline: Int
    var jpegs: [Data]  // kept until the ask is done, for a retry
    let prepMs: Int
    var phase: Phase = .waiting
    var answers: [QuickAnswer] = []
    var questions: [Question] = []
    var issues: [String] = []
    var timedOut = false
    var late = false
    var clientMs: Int?  // tap → answer on this phone
    var ttfaMs: Int?  // relay: request in → answer
    var model: String?
}

@MainActor
@Observable
final class AppModel {
    enum Role: String { case scanner, relay }
    enum RelayStatus: Equatable { case unknown, online(Int), offline }

    var role: Role { didSet { defaults.set(role.rawValue, forKey: "role") } }
    var relays: [RelayProfile] { didSet { defaults.set(try? JSONEncoder().encode(relays), forKey: "relays") } }
    var activeRelayID: UUID? { didSet { defaults.set(activeRelayID?.uuidString, forKey: "activeRelay") } }
    var deadline: Int { didSet { defaults.set(deadline, forKey: "deadline") } }
    var maxLongEdge: Int { didSet { defaults.set(maxLongEdge, forKey: "maxLongEdge") } }
    var speakAnswers: Bool { didSet { defaults.set(speakAnswers, forKey: "speakAnswers") } }

    var asks: [AskItem] = []
    var isAsking = false  // one question request at a time
    var status: RelayStatus = .unknown
    var banner: String?
    var deadlines = [5, 10, 30, 60]
    var profiles: [String: String] = [:]

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var tokens: [UUID: String] = [:]
    @ObservationIgnored private var warmTask: Task<Void, Never>?
    @ObservationIgnored private let speaker = Speaker()

    init() {
        role = Role(rawValue: defaults.string(forKey: "role") ?? "") ?? .scanner
        relays = (defaults.data(forKey: "relays")).flatMap { try? JSONDecoder().decode([RelayProfile].self, from: $0) } ?? []
        activeRelayID = defaults.string(forKey: "activeRelay").flatMap(UUID.init(uuidString:))
        deadline = defaults.object(forKey: "deadline") as? Int ?? 10
        maxLongEdge = defaults.object(forKey: "maxLongEdge") as? Int ?? 1568
        speakAnswers = defaults.object(forKey: "speakAnswers") as? Bool ?? false
    }

    // MARK: Relays

    var activeRelay: RelayProfile? {
        relays.first { $0.id == activeRelayID } ?? relays.first
    }

    func token(for relay: RelayProfile) -> String? {
        if let cached = tokens[relay.id] { return cached }
        let stored = Keychain.get("relay-token.\(relay.id.uuidString)")
        tokens[relay.id] = stored
        return stored
    }

    private var client: RelayClient? {
        guard let relay = activeRelay, let token = token(for: relay) else { return nil }
        return RelayClient(baseURL: relay.baseURL, token: token)
    }

    /// askrelay://pair?url=…&token=…&name=…&kind=mac|ipad
    func handlePairingLink(_ url: URL) {
        guard url.scheme == "askrelay", url.host() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let base = value("url").flatMap(URL.init(string:)), ["http", "https"].contains(base.scheme ?? ""),
              let host = base.host(), let token = value("token"), token.count >= 32 else {
            banner = "This pairing link is not valid."
            return
        }
        var relay = relays.first { $0.baseURL == base } ?? RelayProfile(name: host, kind: "mac", baseURL: base)
        relay.name = value("name") ?? host
        relay.kind = value("kind") ?? "mac"
        relays.removeAll { $0.id == relay.id }
        relays.append(relay)
        Keychain.set(token, for: "relay-token.\(relay.id.uuidString)")
        tokens[relay.id] = token
        role = .scanner
        select(relay)
    }

    func select(_ relay: RelayProfile) {
        activeRelayID = relay.id
        resetSession()
        Task { await prepare() }
    }

    func remove(_ relay: RelayProfile) {
        relays.removeAll { $0.id == relay.id }
        Keychain.delete("relay-token.\(relay.id.uuidString)")
        tokens[relay.id] = nil
        if activeRelayID == relay.id {
            activeRelayID = relays.first?.id
            resetSession()
        }
    }

    // MARK: Session

    private func resetSession() {
        sessionID = nil
        asks = []
        profiles = [:]
        status = .unknown
    }

    func newSession() {
        if let client, let sessionID { Task { await client.endSession(sessionID) } }
        resetSession()
        Task { await prepare() }
    }

    /// Called when the scanner appears: check the relay, open the session, keep connections warm.
    /// The session exists before the first tap, so the first ask doesn't pay for it.
    func prepare() async {
        guard let client else { return }
        await refreshStatus()
        if status != .offline { _ = try? await ensureSession(client) }
        warmTask?.cancel()
        warmTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let client = self?.client else { return }
                await client.warm()
                try? await Task.sleep(for: .seconds(25))
            }
        }
    }

    func pause() {
        warmTask?.cancel()
    }

    private func refreshStatus() async {
        guard let client else { return }
        status = (try? await client.health()).map { .online($0.ms) } ?? .offline
    }

    private func ensureSession(_ client: RelayClient) async throws -> UUID {
        if let sessionID { return sessionID }
        let info = try await client.createSession(deviceLabel: UIDevice.current.model, subject: nil,
                                                  locale: Locale.current.identifier)
        sessionID = info.sessionId
        profiles = info.profiles
        deadlines = info.deadlines
        if !deadlines.contains(deadline) { deadline = Int(info.defaultDeadlineS) }
        return info.sessionId
    }

    // MARK: Asking

    /// Claims the single ask slot. The caller then captures the image and calls `ask` or `cancelAsk`.
    func beginAsk() -> Bool {
        guard !isAsking, activeRelay != nil else { return false }
        isAsking = true
        banner = nil
        return true
    }

    func cancelAsk(_ message: String) {
        isAsking = false
        banner = message
    }

    func ask(jpegs: [Data], tapped: ContinuousClock.Instant) {
        guard let client else {
            cancelAsk("No relay is paired.")
            return
        }
        let prepMs = Self.ms(since: tapped)
        let item = AskItem(id: UUID(), startedAt: Date().addingTimeInterval(-Double(prepMs) / 1000),
                           deadline: deadline, jpegs: jpegs, prepMs: prepMs)
        asks.insert(item, at: 0)
        if asks.count > 50 { asks.removeLast() }
        Task { await run(item.id, client: client, tapped: tapped) }
    }

    func retry(_ id: UUID) {
        guard let index = asks.firstIndex(where: { $0.id == id }), !asks[index].jpegs.isEmpty, let client, beginAsk() else { return }
        asks[index].phase = .waiting
        asks[index].timedOut = false
        Task { await run(id, client: client, tapped: .now) }  // the same key: the relay never answers twice
    }

    private func run(_ id: UUID, client: RelayClient, tapped: ContinuousClock.Instant, mayReopenSession: Bool = true) async {
        guard let item = asks.first(where: { $0.id == id }) else {
            isAsking = false
            return
        }
        do {
            let session = try await ensureSession(client)
            for try await event in client.ask(sessionID: session, jpegs: item.jpegs, deadline: item.deadline,
                                              key: id, prepMs: item.prepMs) {
                apply(event, to: id, tapped: tapped)
            }
            if case .online = status {} else { await refreshStatus() }  // it answered: show it as online again
        } catch RelayError.http(404, _) where mayReopenSession {
            sessionID = nil  // the relay no longer knows this session (restarted or purged): open a new one
            await run(id, client: client, tapped: tapped, mayReopenSession: false)
            return
        } catch {
            fail(id, error.localizedDescription)
            if error is URLError { status = .offline }
        }
        isAsking = false
    }

    private func fail(_ id: UUID, _ message: String) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        asks[index].phase = .failed(message)
    }

    private func apply(_ event: AskEvent, to id: UUID, tapped: ContinuousClock.Instant) {
        guard let index = asks.firstIndex(where: { $0.id == id }) else { return }
        switch event {
        case .accepted(let payload):
            asks[index].model = payload.model
        case .timeout:
            asks[index].timedOut = true
        case .answer(let payload):
            if asks[index].answers.isEmpty {  // a replay after a network retry must not restart the clock
                let elapsed = Self.ms(since: tapped)
                asks[index].clientMs = elapsed
                asks[index].late = payload.late || elapsed > asks[index].deadline * 1000
                if speakAnswers { speaker.say(payload.answers.map(\.answer).joined(separator: ", ")) }
            }
            asks[index].answers = payload.answers
            asks[index].ttfaMs = payload.ttfaMs
            if asks[index].phase == .waiting { asks[index].phase = .answered }
            isAsking = false  // the next question can be asked while the review streams
        case .review(let payload):
            asks[index].questions = payload.questions
            asks[index].issues = payload.issues
        case .done(let result):
            asks[index].model = result.model ?? asks[index].model
            if result.status == "answered" || result.status == "late" {
                asks[index].phase = .done
                asks[index].jpegs = []
            } else {
                asks[index].issues = result.issues
                asks[index].phase = .failed(result.issues.first ?? result.status)
            }
            isAsking = false
        }
    }

    static func ms(since instant: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - instant) / .milliseconds(1))
    }
}
