//  AppModel.swift — app state: the saved relays and their tokens, the sign-in in progress, the
//  session, the asks on screen. One model for every screen. This file holds the state and the rule
//  for a refused token; what the app does is in AppModel+SignIn / Account / Asks / History / Links.

import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The three tabs of the scanner role.
enum MainTab: Hashable, Sendable {
    case answer, history, settings
}

/// A failure the model has already told the user about (or that needs no words): whoever catches
/// it stays quiet.
struct AlreadyNoticed: Error, Sendable {}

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

    enum RelayStatus: Equatable, Sendable {
        case unknown, online(Int), offline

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
    var isAsking = false  // one question request at a time
    var history = HistoryState()

    // MARK: Not shown

    @ObservationIgnored let environment: AppEnvironment
    @ObservationIgnored var timing: Timing
    @ObservationIgnored var sessionID: UUID?
    @ObservationIgnored var warmTask: Task<Void, Never>?
    @ObservationIgnored var contactTask: Task<Void, Never>?
    @ObservationIgnored var historyTask: Task<Void, Never>?
    @ObservationIgnored var searchTask: Task<Void, Never>?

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

    /// Computed from observed stored properties only (`role`, `signIn`, `relays`, `activeRelayID`,
    /// `tokens`): the root view is drawn again whenever the answer changes.
    var route: Route {
        if role == .relay { return .relayMode }
        if signIn != nil { return .signIn }
        guard let relay = activeRelay else { return .welcome }
        return tokens[relay.id] == nil ? .signIn : .tabs
    }

    // MARK: Relays and tokens

    var activeRelay: RelayProfile? {
        relays.first { $0.id == activeRelayID } ?? relays.first
    }

    /// The saved relay at this address, however the address was spelled.
    func relay(at url: URL) -> RelayProfile? {
        relays.first { RelayAddress.same($0.baseURL, url) }
    }

    /// Whether the phone is signed in to this relay (for the list of relays).
    func hasToken(_ relay: RelayProfile) -> Bool {
        tokens[relay.id] != nil
    }

    /// The only place a token is written: the Keychain and the observed dictionary together.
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
    /// the fragment), opened in Safari. nil without a token, and on an iPad relay, which has no page.
    var practicePageURL: URL? {
        guard let relay = activeRelay, relay.kind != "ipad", let token = tokens[relay.id],
              let fragment = token.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) else { return nil }
        var base = relay.baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/#t=" + fragment)
    }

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

    func dismissNotice() {
        notice = nil
    }

    /// The active relay has no token (signed out, a final 401, a relay saved by a link that was
    /// never finished): the sign-in screen is for that relay.
    func showSignInIfSignedOut() {
        guard signIn == nil, let relay = activeRelay, tokens[relay.id] == nil else { return }
        signIn = SignInState(relayURL: relay.baseURL, name: relay.name, kind: relay.kind)
    }

    /// The phone's sign-in to `relay` is over: the token goes, and with it what belonged to it.
    func endSignIn(on relay: RelayProfile) {
        setToken(nil, for: relay.id)
        guard relay.id == activeRelay?.id else { return }
        account = nil
        pause()
        resetSession()
        showSignInIfSignedOut()
    }

    // MARK: A refused token

    /// What `GET /v1/me` says about a token some call was refused with.
    private enum TokenVerdict {
        case good  // 200: the relay is catching up (a new token, a row it had cached)
        case ended  // 401, or 404 / 405 from a relay without accounts: the 401 was right
        case unknown  // anything else: nothing is known, nothing is removed
    }

    private func verdict(on relay: RelayProfile, token: String) async throws -> TokenVerdict {
        do {
            _ = try await RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport).me()
            return .good
        } catch {
            if isCancellation(error) { throw error }
            switch (error as? RelayError)?.status {
            case 401, 404, 405: return .ended
            default: return .unknown  // 502, any 5xx, 429, a body that is not JSON, no answer at all
            }
        }
    }

    /// After a 401 from an authenticated call. Returns when the token is good and the call is worth
    /// sending once more; otherwise says what happened and throws `AlreadyNoticed`.
    /// Only a 401, 404 or 405 answer to `GET /v1/me` ever removes a token.
    func confirmToken(_ token: String, on relay: RelayProfile) async throws {
        switch try await verdict(on: relay, token: token) {
        case .good:
            try await Task.sleep(for: timing.tokenCheckPause)
        case .ended:
            if tokens[relay.id] == token {  // not when the user has signed in again meanwhile
                endSignIn(on: relay)
                notice = .signedOut(relay: relay.name)
            }
            throw AlreadyNoticed()
        case .unknown:
            notice = .signInUnconfirmed
            throw AlreadyNoticed()
        }
    }

    /// One call to the active relay with its token, under the 401 rule: a 401 is checked with
    /// `GET /v1/me`; when that says the token is good the call is sent once more after a pause.
    func authorized<T: Sendable>(_ call: @MainActor (RelayClient) async throws -> T) async throws -> T {
        guard let relay = activeRelay, let token = tokens[relay.id] else {
            notice = .noRelay
            throw AlreadyNoticed()
        }
        let client = RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
        do {
            return try await call(client)
        } catch {
            guard !isCancellation(error), (error as? RelayError)?.status == 401 else { throw error }
        }
        try await confirmToken(token, on: relay)
        do {
            return try await call(client)
        } catch {
            guard !isCancellation(error), (error as? RelayError)?.status == 401 else { throw error }
            notice = .stillRefused
            throw AlreadyNoticed()
        }
    }

    /// What a failed account call says. A 5xx without a `code` is the front door answering for a
    /// Python relay that is not running.
    func failed(_ error: any Error) {
        if isCancellation(error) || error is AlreadyNoticed { return }
        if case .http(let status, _)? = error as? RelayError, status >= 500 {
            notice = .accountServiceDown
        } else {
            notice = Notice(error)
        }
    }
}
