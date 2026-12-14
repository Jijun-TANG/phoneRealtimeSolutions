//  AppModel.swift — app state: the saved relays and their tokens, the sign-in in progress, the
//  session, the asks on screen. One model for every screen. This file holds the state, the route and
//  the saved relays; what the app does is in AppModel+FirstContact / SignIn / Account / Asks /
//  History / Links, and what it does with a 401 in AppModel+RefusedToken.

import Foundation
import Observation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The three tabs of the scanner role.
enum MainTab: Hashable, Sendable {
    case answer, history, settings
}

/// The state of the app and what it does. The screens read it and call it, nothing more.
@MainActor
@Observable
final class AppModel {
    /// What the root view shows.
    enum Route: Equatable, Sendable {
        case relayMode  // this device is a relay
        case signIn  // a relay is being signed into, or the active relay has no token
        case tabs  // Answer | History | Settings
        case welcome  // no relay at all
    }

    /// Whether the active relay answers, as last seen.
    enum RelayStatus: Equatable, Sendable {
        case unknown
        case online(Int)  // the round trip in milliseconds
        case offline

        /// Whether it answered, however slowly.
        var isOnline: Bool {
            if case .online = self { true } else { false }
        }

        /// Next to the relay's name: "12 ms", "offline", or nothing before the first check.
        var text: String {
            switch self {
            case .unknown: ""
            case .online(let ms): "\(ms) ms"
            case .offline: "offline"
            }
        }

        /// For VoiceOver, where the dot's colour says nothing.
        var label: String {
            switch self {
            case .unknown: "Relay not checked yet"
            case .online(let ms): "Relay online, \(ms) milliseconds"
            case .offline: "Relay unreachable"
            }
        }
    }

    /// Every wait the model does, so that a test can make them all short.
    struct Timing: Sendable {
        /// Between two `POST /v1/warm` while answer mode is on screen.
        var warmInterval: Duration = .seconds(25)
        /// After a 401 that `GET /v1/me` contradicts: the relay is catching up, the call is sent once more.
        var tokenCheckPause: Duration = .seconds(1)
        /// Before the one automatic retry of a first request iOS may have failed (its local-network alert).
        var firstContactRetry: Duration = .seconds(2)
        /// The ask stream's waits between attempts (`RelayClient.ask`).
        var askRetryDelays: [Duration] = [.milliseconds(400), .milliseconds(1500)]
        var now: @Sendable () -> Date = { Date() }
    }

    // MARK: Kept in UserDefaults (the same keys as the first version of the app)

    var role: AppRole { didSet { StoredState.save(role, to: environment.defaults) } }
    var relays: [RelayProfile] { didSet { StoredState.save(relays, to: environment.defaults) } }
    var activeRelayID: UUID? { didSet { StoredState.save(activeRelayID: activeRelayID, to: environment.defaults) } }
    var settings: AppSettings { didSet { if settings != oldValue { settings.save(to: environment.defaults) } } }

    // MARK: On screen

    /// The token of each relay that has one. Observed, so that `route` changes on screen when one
    /// comes or goes; the Keychain holds the same values. `setToken` is the only writer.
    private(set) var tokens: [UUID: String] = [:]
    /// The relay being signed into; nil when nobody is signing in.
    var signIn: SignInState?
    /// The first request to a relay that has not answered yet: the typed address or a link's code, kept for Retry.
    var pendingContact: PendingContact?
    var isConnecting = false
    /// A link to a relay this phone does not know, waiting for the user's yes.
    var pendingLink: PendingLink?
    var account: Account?
    var notice: Notice?

    var status = RelayStatus.unknown
    var deadlines = [5, 10, 30, 60]
    var profiles: [String: String] = [:]  // "10" → the model that answers a 10 s ask on this relay
    var provider: String?  // "anthropic", "fake", …: known once the session is open

    var capture = CaptureFlow()
    var asks: [AskItem] = []
    /// The ask that waits for its answer, one at a time. Only its own answer, or its own end, makes room for the next.
    var asking: UUID?
    /// The questions sent meanwhile, in the order of sending. They are in `asks` too, waiting.
    var queue: [UUID] = []
    var history = HistoryState()

    // MARK: Not shown

    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored var timing: Timing
    @ObservationIgnored var sessionID: UUID?
    @ObservationIgnored var warmTask: Task<Void, Never>?
    @ObservationIgnored var contactTask: Task<Void, Never>?
    @ObservationIgnored var historyTask: Task<Void, Never>?
    @ObservationIgnored var searchTask: Task<Void, Never>?

    /// Loads what this device has stored: the role, the relays with their tokens, the settings.
    ///
    /// No request is made. Without a token for the active relay the sign-in screen is up from the start.
    ///
    /// - Parameters:
    ///   - environment: `AppEnvironment`, the device, or the fakes of a test.
    ///   - timing: `Timing`, the model's waits, short in a test.
    init(environment: AppEnvironment, timing: Timing = Timing()) {
        self.environment = environment
        self.timing = timing
        role = StoredState.role(in: environment.defaults)
        let relays = StoredState.relays(in: environment.defaults)
        self.relays = relays
        activeRelayID = StoredState.activeRelayID(in: environment.defaults)
        settings = AppSettings(defaults: environment.defaults)
        for relay in relays {
            tokens[relay.id] = environment.secrets.get(StoredState.tokenKey(for: relay.id))
        }
        showSignInIfSignedOut()
    }

    // MARK: Route

    /// The screen the app is on. Computed from observed stored properties only (`role`, `signIn`, `relays`,
    /// `activeRelayID`, `tokens`): the root view is drawn again whenever the answer changes.
    var route: Route {
        if role == .relay { return .relayMode }
        if signIn != nil { return .signIn }
        guard let relay = activeRelay else { return .welcome }
        return tokens[relay.id] == nil ? .signIn : .tabs
    }

    // MARK: Relays and tokens

    /// The relay in use: the one chosen, or the first when that one is gone. nil when none is saved.
    var activeRelay: RelayProfile? {
        relays.first { $0.id == activeRelayID } ?? relays.first
    }

    /// Finds the saved relay at an address, however the address was spelled.
    ///
    /// - Parameter url: `URL`, a base URL.
    /// - Returns: `RelayProfile?`, nil for a relay this phone does not know.
    func relay(at url: URL) -> RelayProfile? {
        relays.first { RelayAddress.same($0.baseURL, url) }
    }

    /// Whether the phone is signed in to a relay (for the list of relays).
    ///
    /// - Parameter relay: `RelayProfile`
    /// - Returns: `Bool`
    func hasToken(_ relay: RelayProfile) -> Bool {
        tokens[relay.id] != nil
    }

    /// Stores or forgets a relay's token. The only place one is written: the Keychain and the observed dictionary
    /// together.
    ///
    /// - Parameters:
    ///   - token: `String?`, nil to forget it.
    ///   - relayID: `UUID`
    func setToken(_ token: String?, for relayID: UUID) {
        let key = StoredState.tokenKey(for: relayID)
        if let token {
            environment.secrets.set(token, for: key)
        } else {
            environment.secrets.delete(key)
        }
        tokens[relayID] = token
    }

    /// The active relay with its token; nil when there is nothing to call.
    var client: RelayClient? {
        guard let relay = activeRelay, let token = tokens[relay.id] else { return nil }
        return RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
    }

    /// The active relay's page with the token in its fragment (the page keeps the token and removes
    /// the fragment), opened in Safari. nil without a token, and on a device in Relay mode, which has no page.
    var practicePageURL: URL? {
        guard let relay = activeRelay, relay.kind == "mac", let token = tokens[relay.id],
            let fragment = token.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
        else { return nil }
        return RelayAddress.page("/#t=" + fragment, of: relay.baseURL)
    }

    /// Makes a relay the active one and opens a session on it, or the sign-in screen when it has no token.
    ///
    /// - Parameter relay: `RelayProfile`, one of `relays`.
    /// - Returns: `Task<Void, Never>`, ends when the relay has been checked and its session opened.
    @discardableResult
    func select(_ relay: RelayProfile) -> Task<Void, Never> {
        activeRelayID = relay.id
        account = nil
        notice = nil
        resetSession()
        signIn = nil
        showSignInIfSignedOut()
        return Task { await prepare() }
    }

    /// Forgets a relay and its token. When it was the active one, the first that is left takes its place.
    ///
    /// - Parameter relay: `RelayProfile`
    func remove(_ relay: RelayProfile) {
        relays.removeAll { $0.id == relay.id }
        setToken(nil, for: relay.id)
        if let state = signIn, RelayAddress.same(state.relayURL, relay.baseURL) { signIn = nil }
        if activeRelayID == relay.id {
            activeRelayID = relays.first?.id
            account = nil
            pause()
            resetSession()
        }
        showSignInIfSignedOut()
    }

    /// Closes the banner.
    func dismissNotice() {
        notice = nil
    }

    /// Opens the sign-in screen when the active relay has no token.
    ///
    /// That is: signed out, a final 401, a relay saved by a link that was never finished. A sign-in already on screen
    /// is left alone.
    func showSignInIfSignedOut() {
        guard signIn == nil, let relay = activeRelay, tokens[relay.id] == nil else { return }
        signIn = SignInState(relayURL: relay.baseURL, name: relay.name, kind: relay.kind)
    }

    /// Ends this phone's sign-in to a relay: the token goes, and with it what belonged to it.
    ///
    /// - Parameter relay: `RelayProfile`. When it is the active one, the sign-in screen follows.
    func endSignIn(on relay: RelayProfile) {
        setToken(nil, for: relay.id)
        guard relay.id == activeRelay?.id else { return }
        account = nil
        pause()
        resetSession()
        showSignInIfSignedOut()
    }

    // MARK: Tasks

    /// The task of an entry point that had nothing to wait for.
    static var nothing: Task<Void, Never> { Task {} }
}
