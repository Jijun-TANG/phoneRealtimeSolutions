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
    /// `Bench` makes two of these for every test: the list of spoken answers and the clock of the model. The sign-in
    /// tests make one where a closure that the app calls has to hand something back to the test, such as the address
    /// the web sheet was opened with.
    ///
    /// - Parameter value: `Value`.
    init(_ value: Value) {
        stored = value
    }

    /// The value now. A read and a write each take the lock on their own: changing it in place (`append`) is two steps,
    /// for one caller at a time.
    ///
    /// `AppModel` reads the clock of the bench here each time it asks `timing.now` for the time, and `Bench.advance`
    /// moves it. The spoken answers are added by the `speak` closure of `Bench.model`, on the main actor, where the
    /// model and its tests run, and the test reads them when the ask is over.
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
    ///
    /// The closure that `watchRoute` hands to Observation, the framework by which SwiftUI learns what to draw again,
    /// calls this just before the watched property changes. Swift allows it to run on any thread, which is why the flag
    /// has a lock. Nothing else happens at that moment: the test looks at `isSet` later.
    func set() {
        lock.withLock { fired = true }
    }

    /// Whether it was.
    ///
    /// A test reads this right after the step that should have changed the screen, together with `AppModel.route`. The
    /// route alone could be right although SwiftUI was never told of the change, and only this value shows the
    /// difference.
    var isSet: Bool {
        lock.withLock { fired }
    }
}

/// Starts watching `model.route` the way SwiftUI does.
///
/// The box is set when a stored property the route read is about to change. A route that changes without this
/// firing would not change on screen.
///
/// A test calls it just before the step that must change the screen: a sign-in, a sign-out, another relay. Reading the
/// route inside `withObservationTracking` tells the system which properties it depends on, `tokens` and `signIn` among
/// them. On the phone `RootView`, the view around every screen, depends on the route in the same way, and that is how
/// one screen gives way to another.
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
    ///
    /// `model` hands this store to the app, and `save` writes into it before there is an app. A few tests put a value
    /// of their own in first, such as a time limit that the relay does not offer. Others read it at the end, to see
    /// what the next start would find.
    var defaults: UserDefaults { scratch.defaults }

    /// No wait at all, and a warm loop that sends once.
    ///
    /// `model` gives this to every `AppModel` of the test, so the pause after a refused token and the waits between two
    /// attempts cost no time. Only the warm-up loop gets a long wait: without one it would send calls all through the
    /// test, and with an hour it sends a single one and sleeps. `now` reads the clock of the bench, which stands still
    /// until `advance` moves it.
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
    /// `signedIn` calls this, and so does a test that wants an empty phone or the next start of the app. It puts the
    /// fakes where a device has its own parts: the scripted relay for the network, `MemorySecrets` for the Keychain,
    /// and a list for the loudspeaker. `AppModel.init` then reads the stored relays and tokens at once, so whatever
    /// `save` writes must be there before. No request goes out yet.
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
    /// `signedIn` calls this before it makes the model. Some tests call it themselves, for a second relay or for one
    /// without a token. It writes with `StoredState`, which `AppModel` uses too, and puts the token under the name
    /// where `AppModel.init` looks for it. A model that exists already notices nothing, because it reads this storage
    /// only at its start.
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
    /// Most tests of the app model begin with this. It runs `save`, then `relayIsUp`, then `model`, in this order, so
    /// the app finds its relay and its token at once and shows the tabs. Nothing has been sent when it returns: the
    /// test scripts the other replies it needs with `FakeTransport.on` and then calls the model.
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
    ///
    /// `signedIn` calls this, and so do the tests of the links, where the phone does not know the relay yet. The two
    /// replies are what `AppModel.prepare` needs, which also runs at the end of every sign-in. They stay for all later
    /// requests, so a second session opened in the same test gets the same id. The warm-up call is not scripted: it
    /// gets a 404, which `RelayClient.warm` ignores.
    func relayIsUp() {
        transport.on("GET", "/healthz", .json(Self.health))
        transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
    }

    /// Moves the model's clock forward: a nonce or a code grows old without a wait.
    ///
    /// The tests of things that grow old call this between two steps: the code of a link, a first contact that has
    /// failed, the nonce for a sign-in with Apple. It only changes `clock`: nothing in the app runs because of it, and
    /// the next call of the model finds that the time has passed. The pauses that a task sleeps through follow the real
    /// clock and are not moved by it.
    ///
    /// - Parameter seconds: `TimeInterval`.
    func advance(seconds: TimeInterval) {
        clock.value = clock.value.addingTimeInterval(seconds)
    }

    /// The requests one route of the scripted relay has received.
    ///
    /// Many tests of the app model end with this: how often a route was called, and what the first or the last request
    /// carried. It passes the question on to `FakeTransport.requests` and can be called while an ask is still under
    /// way. The tests of the asks have a shorter name for their own route, `asksSent`.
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
    /// A test takes a request out of `sent` and asks here which token it carried. That matters when another relay is
    /// chosen, when a link has just paired the phone, and for the routes of signing in, which must not get a token at
    /// all.
    ///
    /// - Parameter request: `URLRequest?`.
    /// - Returns: `String?`, nil without a request, or without the header.
    func bearer(_ request: URLRequest?) -> String? {
        request?.value(forHTTPHeaderField: "Authorization")
    }
}
