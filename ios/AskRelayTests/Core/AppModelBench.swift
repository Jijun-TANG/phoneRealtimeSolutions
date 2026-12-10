//  AppModelBench.swift — what every app-model test stands on: a model over a scripted relay, an
//  in-memory secret store and a UserDefaults of its own, with every wait set to nothing.

import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import AskRelay

/// A value several closures share, behind a lock.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Set by the `onChange` of `withObservationTracking`, which is `@Sendable`.
final class Fired: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func set() {
        lock.withLock { fired = true }
    }

    var isSet: Bool {
        lock.withLock { fired }
    }
}

/// Starts watching `model.route` the way SwiftUI does: the box is set when a stored property the
/// route read is about to change. A route that changes without this firing would not change on screen.
@MainActor
func watchRoute(_ model: AppModel) -> Fired {
    let fired = Fired()
    withObservationTracking { _ = model.route } onChange: { fired.set() }
    return fired
}

@MainActor
final class Bench {
    static let mac = URL(string: "http://mac.local:8000")!
    static let secure = URL(string: "https://mac.tail1234.ts.net")!
    static let health = #"{"ok":true,"name":"Studio","kind":"mac"}"#
    static let sessionID = "829bde89-2c30-42ef-a97b-5e75035481cd"  // the one in Samples.sessionCreate
    static let asksPath = "/v1/sessions/\(sessionID)/asks"

    let transport = FakeTransport()
    let secrets = MemorySecrets()
    let scratch = ScratchDefaults()
    let spoken = Locked<[String]>([])
    let clock = Locked(Date(timeIntervalSince1970: 1_800_000_000))

    var defaults: UserDefaults { scratch.defaults }

    /// No wait at all, and a warm loop that sends once.
    var timing: AppModel.Timing {
        var timing = AppModel.Timing()
        timing.warmInterval = .seconds(3600)
        timing.tokenCheckPause = .zero
        timing.firstContactRetry = .zero
        timing.askRetryDelays = [.zero, .zero]
        timing.now = { [clock] in clock.value }
        return timing
    }

    func model() -> AppModel {
        let environment = AppEnvironment(transport: transport, secrets: secrets, defaults: defaults, deviceLabel: "iPhone de test",
                                         speak: { [spoken] text in spoken.value.append(text) })
        return AppModel(environment: environment, timing: timing)
    }

    /// Saves a relay the way the app stores it, before the model is made: a phone that was paired earlier.
    @discardableResult
    func save(_ relay: RelayProfile, token: String? = "tok-1", active: Bool = true) -> RelayProfile {
        StoredState.save(StoredState.relays(in: defaults) + [relay], to: defaults)
        if active { StoredState.save(activeRelayID: relay.id, to: defaults) }
        if let token { secrets.set(token, for: StoredState.tokenKey(for: relay.id)) }
        return relay
    }

    /// A model signed in to the Mac relay, with the relay answering the calls of `prepare()`.
    func signedIn(kind: String = "mac", url: URL = Bench.mac) -> (model: AppModel, relay: RelayProfile) {
        let relay = save(RelayProfile(name: "Studio", kind: kind, baseURL: url))
        relayIsUp()
        return (model(), relay)
    }

    func relayIsUp() {
        transport.on("GET", "/healthz", .json(Self.health))
        transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
    }

    func advance(seconds: TimeInterval) {
        clock.value = clock.value.addingTimeInterval(seconds)
    }

    func sent(_ method: String, _ path: String) -> [URLRequest] {
        transport.requests(method, path)
    }

    func bearer(_ request: URLRequest?) -> String? {
        request?.value(forHTTPHeaderField: "Authorization")
    }
}
