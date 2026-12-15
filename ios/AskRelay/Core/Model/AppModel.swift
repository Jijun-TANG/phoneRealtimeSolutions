//  AppModel.swift — app state: the saved relays and their tokens, the sign-in in progress, the
//  session, the asks on screen. One model for every screen. This file holds the state, the route and
//  the saved relays; what the app does is in AppModel+FirstContact / SignIn / Account / Asks /
//  Direct / History / Links, and what it does with a 401 in AppModel+RefusedToken.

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
        ///
        /// `StatusDot` goes by it to draw its dot green. `refreshStatus` has set the status before, in `prepare` or at
        /// the end of an ask.
        var isOnline: Bool {
            if case .online = self { true } else { false }
        }

        /// Next to the relay's name: "12 ms", "offline", or nothing before the first check.
        ///
        /// `RelayStatusBar` writes it over the camera picture, `RelaysView` beside the relay in use, and `SettingsView`
        /// in the row for the status. The milliseconds were measured by `RelayClient.health`.
        var text: String {
            switch self {
            case .unknown: ""
            case .online(let ms): "\(ms) ms"
            case .offline: "offline"
            }
        }

        /// For VoiceOver, where the dot's colour says nothing.
        ///
        /// `StatusDot` and `SettingsView` give it to VoiceOver in place of the short `text`.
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
    /// Direct mode: this device asks the model itself. `answerDirectly` switches it, and choosing a relay ends it.
    var isDirect: Bool { didSet { StoredState.save(isDirect: isDirect, to: environment.defaults) } }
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
    /// `AskRelayApp` makes the one model of the app when it starts, with `AppEnvironment.live`; each test makes its own
    /// over fakes. `StoredState` and `AppSettings` read what was saved, and then the token of each relay comes out of
    /// the Keychain, where iOS keeps secrets. `showSignInIfSignedOut` is the last step, so `route` names the right
    /// screen before anything is drawn. The first request follows later, when `AnswerView` appears and calls `prepare`.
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
        isDirect = StoredState.isDirect(in: environment.defaults)
        settings = AppSettings(defaults: environment.defaults)
        for relay in relays {
            tokens[relay.id] = environment.secrets.get(StoredState.tokenKey(for: relay.id))
        }
        showSignInIfSignedOut()
    }

    // MARK: Route

    /// The screen the app is on. Computed from observed stored properties only (`role`, `signIn`, `isDirect`, `relays`,
    /// `activeRelayID`, `tokens`): the root view is drawn again whenever the answer changes.
    ///
    /// `RootView` switches over it to choose the screen. The order matters: Relay mode comes before everything else,
    /// and a sign-in on its way covers the tabs even when another relay is in use. In direct mode `activeRelay` is
    /// never nil and `token(of:)` always has a token, so the tabs come even when no relay is saved.
    var route: Route {
        if role == .relay { return .relayMode }
        if signIn != nil { return .signIn }
        guard let relay = activeRelay else { return .welcome }
        return token(of: relay) == nil ? .signIn : .tabs
    }

    // MARK: Relays and tokens

    /// The relay in use: the one chosen, or the first when that one is gone. nil when none is saved.
    ///
    /// In direct mode it is this device itself, whatever is saved. Every request, the route and the words on screen start
    /// from here, so this line is what turns the mode on for all of them.
    ///
    /// `route`, `client`, `run` and `authorized` all begin with it, and the screens show its name. `answerDirectly`
    /// changes it by turning `isDirect` on or off, and `select`, `finishSignIn` and `remove` by storing another
    /// `activeRelayID`, which counts only while direct mode is off. `select` and `finishSignIn` turn direct mode off
    /// first. The list, that id and `isDirect` are all watched by SwiftUI, so every screen follows by itself.
    var activeRelay: RelayProfile? {
        isDirect ? .direct : relays.first { $0.id == activeRelayID } ?? relays.first
    }

    /// Gives the token a request to a relay carries: read by `route`, `client`, `authorized` and the ask itself (`run`).
    ///
    /// - Parameter relay: `RelayProfile`, a saved one, or `.direct`, which is always signed in.
    /// - Returns: `String?`, nil when the phone is signed out of it.
    func token(of relay: RelayProfile) -> String? {
        relay.id == RelayProfile.direct.id ? RelayProfile.directToken : tokens[relay.id]
    }

    /// Finds the saved relay at an address, however the address was spelled.
    ///
    /// Whoever is about to meet a relay asks here first whether the phone knows it already. `handle` then opens the
    /// link without a question to the user, and `connect` skips the sign-in when a token is there too. `open` and
    /// `finishSignIn` update the saved relay in place of adding it a second time. `SignInView` shows its Cancel button
    /// only when nothing comes back.
    ///
    /// - Parameter url: `URL`, a base URL.
    /// - Returns: `RelayProfile?`, nil for a relay this phone does not know.
    func relay(at url: URL) -> RelayProfile? {
        relays.first { RelayAddress.same($0.baseURL, url) }
    }

    /// Whether the phone is signed in to a relay (for the list of relays).
    ///
    /// `connect` asks it before it opens a sign-in: a known relay with a token is simply selected. `RelaysView` writes
    /// Signed out under a relay without one. A yes does not mean that the relay still accepts the token: only the next
    /// call shows that, and then `confirmToken` deals with it.
    ///
    /// - Parameter relay: `RelayProfile`
    /// - Returns: `Bool`
    func hasToken(_ relay: RelayProfile) -> Bool {
        tokens[relay.id] != nil
    }

    /// Stores or forgets a relay's token. The only place one is written: the Keychain and the observed dictionary
    /// together.
    ///
    /// The token is what proves to a relay who is calling. A pairing link brings one here by way of `open`, a sign-in
    /// by way of `finishSignIn`, and a new password by way of `changePassword`. `remove` and `endSignIn` come with nil.
    /// `route` reads `tokens`, so this step moves the app from the sign-in screen to the tabs or back. A request that
    /// is already on its way keeps the token it left with; should it be refused, `confirmToken` compares the two.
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
    ///
    /// `refreshStatus`, `newSession`, `signOut` and the warm-up task of `prepare` call the relay with it, while `ask`
    /// and `retry` only look whether there is one. It is made anew at each reading, so the warm-up follows a change of
    /// relay without being told. In direct mode its relay is `RelayProfile.direct`, and `DirectTransport` answers its
    /// calls inside the app, where the warm-up keeps the connection to the provider open.
    var client: RelayClient? {
        guard let relay = activeRelay, let token = token(of: relay) else { return nil }
        return RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
    }

    /// The active relay's page with the token in its fragment (the page keeps the token and removes
    /// the fragment), opened in Safari. nil without a token, and on a device in Relay mode, which has no page.
    ///
    /// `SettingsView` and `AccountView` show it as a link, and leave the link out when there is none. In Safari the
    /// script of the relay's page finds the token in `boot` and signs in with it, so the user types nothing.
    var practicePageURL: URL? {
        guard let relay = activeRelay, relay.kind == "mac", let token = tokens[relay.id],
            let fragment = token.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
        else { return nil }
        return RelayAddress.page("/#t=" + fragment, of: relay.baseURL)
    }

    /// Makes a relay the active one and opens a session on it, or the sign-in screen when it has no token. Direct mode
    /// ends: whoever picks a relay wants that one to answer.
    ///
    /// Called by the list of relays, a pairing link (`open`) and a typed address that is known (`connect`). It sets which
    /// relay is in use, then `relayChanged` does the rest.
    ///
    /// A tap in `RelaysView` leads here, and so do `connect`, with a typed address the phone is signed in to, and
    /// `open`, after a pairing link. What belonged to the old relay is cleared in one go on the main actor, where
    /// nothing can be drawn in between. Then `prepare` runs in a task of its own, checks the new relay and opens a
    /// session. An ask that is still on its way to the old relay is not stopped, but its card is gone and its events
    /// are dropped.
    ///
    /// - Parameter relay: `RelayProfile`, one of `relays`.
    /// - Returns: `Task<Void, Never>`, ends when the relay has been checked and its session opened.
    @discardableResult
    func select(_ relay: RelayProfile) -> Task<Void, Never> {
        isDirect = false
        activeRelayID = relay.id
        return relayChanged()
    }

    /// Starts over after another relay came into use: nothing of the one before stays on screen.
    ///
    /// Called by `select` and `answerDirectly`, once `activeRelay` has its new value. What it clears is gone when it
    /// returns. The requests follow in a task of their own (`prepare`: the check, the session, the warm-up), so the
    /// screen changes at once.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the relay has been checked and its session opened.
    func relayChanged() -> Task<Void, Never> {
        account = nil
        notice = nil
        resetSession()
        signIn = nil
        showSignInIfSignedOut()
        return Task { await prepare() }
    }

    /// Forgets a relay and its token. When it was the active one, the first that is left takes its place.
    ///
    /// In direct mode that relay was only remembered: the questions on screen and their session are not its own, and stay.
    ///
    /// A swipe in `RelaysView` calls it, and `deleteAccount` once the relay has deleted the account. After a swipe the
    /// relay itself knows nothing of it: the account and its history stay there. If it was the relay in use, `pause`
    /// ends its warm-up calls and `resetSession` empties the screens. Outside direct mode `route` then leads to the
    /// next relay, to its sign-in screen, or to the welcome screen when no relay is left.
    ///
    /// - Parameter relay: `RelayProfile`
    func remove(_ relay: RelayProfile) {
        relays.removeAll { $0.id == relay.id }
        setToken(nil, for: relay.id)
        if let state = signIn, RelayAddress.same(state.relayURL, relay.baseURL) { signIn = nil }
        if activeRelayID == relay.id {
            activeRelayID = relays.first?.id
            if !isDirect {
                account = nil
                pause()
                resetSession()
            }
        }
        showSignInIfSignedOut()
    }

    /// Closes the banner.
    ///
    /// The cross on `NoticeBanner` calls it. Only the sentence goes: a first contact in `pendingContact` is kept, and
    /// `sceneBecameActive` may still try it once more.
    func dismissNotice() {
        notice = nil
    }

    /// Opens the sign-in screen when the active relay has no token.
    ///
    /// That is: signed out, a final 401, a relay saved by a link that was never finished. A sign-in already on screen
    /// is left alone.
    ///
    /// `init`, `relayChanged`, `remove` and `endSignIn` call it once it is clear which relay is in use. It sends
    /// nothing itself: `SignInView` appears and calls `signInAppeared`, which asks the relay what it offers.
    /// `cancelSignIn` and `signInAppeared` come here too. Without a token `route` shows the sign-in screen in any case,
    /// and this tells that screen which relay it is for. In direct mode it opens nothing, because `token(of:)` always
    /// has a token for this device.
    func showSignInIfSignedOut() {
        guard signIn == nil, let relay = activeRelay, token(of: relay) == nil else { return }
        signIn = SignInState(relayURL: relay.baseURL, name: relay.name, kind: relay.kind)
    }

    /// Ends this phone's sign-in to a relay: the token goes, and with it what belonged to it.
    ///
    /// `signOut` ends here because the user wants it, `signOutEverywhere` once the relay has agreed, and `confirmToken`
    /// when the relay no longer accepts the token. Unlike in `remove`, the relay stays in the list. `pause` stops the
    /// warm-up calls at once, `resetSession` empties the screens, and the sign-in screen comes up for the same relay.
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
    ///
    /// `perform`, `send`, `handle` and the other functions that return a task give this back when there is nothing to
    /// do. The caller can then always wait for the end, and here the end comes at once.
    static var nothing: Task<Void, Never> { Task {} }
}
