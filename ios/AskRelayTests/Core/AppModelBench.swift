//  AppModelBench.swift — what every app-model test stands on: a model over a scripted relay, an
//  in-memory secret store and a UserDefaults of its own, with every wait set to nothing.

import Foundation
import Observation

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A value several closures share, behind a lock.
final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    /// Starts with a value.
    ///
    /// - Parameter value: `Value`.
    init(_ value: Value) {
        stored = value
    }

    /// The value now. A read and a write each take the lock on their own: changing it in place (`append`) is two steps,
    /// for one caller at a time.
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Set by the `onChange` of `withObservationTracking`, which is `@Sendable`.
final class Fired: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    /// Records that the change was announced.
    func set() {
        lock.withLock { fired = true }
    }

    /// Whether it was.
    var isSet: Bool {
        lock.withLock { fired }
    }
}

/// Starts watching `model.route` the way SwiftUI does.
///
/// The box is set when a stored property the route read is about to change. A route that changes without this
/// firing would not change on screen.
///
/// - Parameter model: `AppModel`.
/// - Returns: `Fired`, set by the first change only: watch again for the next.
@MainActor
func watchRoute(_ model: AppModel) -> Fired {
    let fired = Fired()
    withObservationTracking {
        _ = model.route
    } onChange: {
        fired.set()
    }
    return fired
}

/// One phone of one test: its relay, its secrets, its defaults, its clock, and what it has spoken.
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

    /// Shared by every model of this bench: a second model is the next launch of the app.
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

    /// Launches the app on this phone.
    ///
    /// - Returns: `AppModel`, started from what the phone has stored so far.
    func model() -> AppModel {
        let environment = AppEnvironment(
            transport: transport, secrets: secrets, defaults: defaults, deviceLabel: "iPhone de test",
            speak: { [spoken] text in spoken.value.append(text) })
        return AppModel(environment: environment, timing: timing)
    }

    /// Saves a relay the way the app stores it, before the model is made: a phone that was paired earlier.
    ///
    /// - Parameters:
    ///   - relay: `RelayProfile`.
    ///   - token: `String?`, nil: the phone is signed out of it.
    ///   - active: `Bool`, whether it is the relay in use.
    /// - Returns: `RelayProfile`, the same relay.
    @discardableResult
    func save(_ relay: RelayProfile, token: String? = "tok-1", active: Bool = true) -> RelayProfile {
        StoredState.save(StoredState.relays(in: defaults) + [relay], to: defaults)
        if active { StoredState.save(activeRelayID: relay.id, to: defaults) }
        if let token { secrets.set(token, for: StoredState.tokenKey(for: relay.id)) }
        return relay
    }

    /// A model signed in to the Mac relay, with the relay answering the calls of `prepare()`.
    ///
    /// - Parameters:
    ///   - kind: `String`, "mac", or "ipad" for a relay without accounts and history.
    ///   - url: `URL`, the relay's address.
    /// - Returns: `(model: AppModel, relay: RelayProfile)`, the model, and the relay it is signed in to.
    func signedIn(kind: String = "mac", url: URL = Bench.mac) -> (model: AppModel, relay: RelayProfile) {
        let relay = save(RelayProfile(name: "Studio", kind: kind, baseURL: url))
        relayIsUp()
        return (model(), relay)
    }

    /// Scripts a relay that answers `/healthz` and opens a session.
    func relayIsUp() {
        transport.on("GET", "/healthz", .json(Self.health))
        transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
    }

    /// Moves the model's clock forward: a nonce or a code grows old without a wait.
    ///
    /// - Parameter seconds: `TimeInterval`.
    func advance(seconds: TimeInterval) {
        clock.value = clock.value.addingTimeInterval(seconds)
    }

    /// The requests one route of the scripted relay has received.
    ///
    /// - Parameters:
    ///   - method: `String`.
    ///   - path: `String`.
    /// - Returns: `[URLRequest]`, in order.
    func sent(_ method: String, _ path: String) -> [URLRequest] {
        transport.requests(method, path)
    }

    /// The `Authorization` header of a request.
    ///
    /// - Parameter request: `URLRequest?`.
    /// - Returns: `String?`, nil without a request, or without the header.
    func bearer(_ request: URLRequest?) -> String? {
        request?.value(forHTTPHeaderField: "Authorization")
    }
}
