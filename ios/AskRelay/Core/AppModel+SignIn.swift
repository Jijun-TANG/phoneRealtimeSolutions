//  AppModel+SignIn.swift — reaching a relay for the first time and signing in to it: the typed
//  address, email and password, Apple, Google, the relay's own page (passkeys).

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The three forms of the sign-in screen.
enum SignInMode: Hashable, Sendable, CaseIterable {
    case signIn, createAccount, resetPassword
}

/// The relay being signed into, and what the sign-in screen shows about it.
struct SignInState: Equatable, Sendable {
    /// The relay's nonce for Sign in with Apple: the button sends `hash`, the relay gets `nonce` back.
    struct Challenge: Equatable, Sendable {
        let nonce: String
        let hash: String  // lower-case hex of SHA-256 over the nonce
        let fetchedAt: Date
    }

    var relayURL: URL
    var name: String
    var kind: String  // "mac" | "ipad" | "iphone"
    /// What the relay offers; nil until it has answered, and on a relay without accounts.
    var config: AuthConfig?
    /// The relay has no accounts (the iPad relay, an older Mac relay): its pairing QR code is the only way in.
    var pairingOnly = false
    var isLoading = false  // the relay is being asked what it offers
    var challenge: Challenge?
    var isBusy = false  // a sign-in is on its way: the buttons wait
    var error: SignInError?
    /// The form a link asked for, and what it filled in. The screen copies these into its own fields.
    var mode = SignInMode.signIn
    var email = ""
    var inviteCode = ""
    var resetCode = ""
    /// Apple gives the name once, at the first authorisation: kept until a sign-in succeeds.
    var appleName = ""

    var host: String {
        RelayAddress.host(of: relayURL) ?? relayURL.absoluteString
    }

    var isPlainHTTP: Bool {
        relayURL.scheme?.lowercased() == "http"
    }

    var offersEmail: Bool {
        config?.providers.contains("email") == true
    }

    /// A browser only allows passkeys on https: at an http address the button is replaced by `passkeyNote`.
    var offersPasskey: Bool {
        config?.providers.contains("passkey") == true && !isPlainHTTP
    }

    var offersApple: Bool {
        config?.providers.contains("apple") == true
    }

    var offersGoogle: Bool {
        config?.providers.contains("google") == true && config?.googleClientId != nil
    }

    /// Above the password field of a relay reached over plain http.
    var httpWarning: String? {
        guard isPlainHTTP, config != nil else { return nil }
        let warning = "This relay is not encrypted (http): anyone on this Wi-Fi could read what you type here. "
            + "Use a password you use nowhere else, or type none: on the Mac's page choose Account › Connect an iPhone and scan the code."
        return offersApple || offersGoogle
            ? warning + " Signing in with Google or Apple also keeps your password off this network." : warning
    }

    /// In place of "Sign in with a passkey" at an http address.
    var passkeyNote: String? {
        guard isPlainHTTP, config?.providers.contains("passkey") == true else { return nil }
        return "Passkeys need an https:// address and this relay is at http://. Connect with the QR code from the Mac's page, "
            + "or with email and password. For one passkey on the Mac and the iPhone, give the relay an https address: guide, section 8."
    }

    /// Under the row "Why is there no Apple or Google button?", shown when one of them is missing.
    var missingProvidersNote: String? {
        guard config != nil, !(offersApple && offersGoogle) else { return nil }
        return "Google sign-in is off on this relay until GOOGLE_CLIENT_ID is set on the Mac (guide, section 9). "
            + "Sign in with Apple is off until APPLE_BUNDLE_ID is set, and it only works in an app built with a paid "
            + "Apple Developer membership (guide, section 10)."
    }

    /// On a relay without accounts.
    var pairingNote: String? {
        pairingOnly ? "This relay has no accounts. Pair with its QR code: point the iPhone's Camera app at the code the relay shows." : nil
    }
}

/// The first request to a relay, not answered yet. iOS shows its local-network alert at the app's
/// first request to a local address and can fail that request before the user has answered, and
/// nothing tells the app the answer: so the attempt is kept (the typed address, or a link's
/// one-time code, in memory only) and tried again.
struct PendingContact: Equatable, Sendable {
    enum Purpose: Equatable, Sendable {
        /// Open the sign-in screen for this relay, with what a link filled in.
        case signIn(mode: SignInMode, email: String, inviteCode: String, resetCode: String)
        /// Exchange the one-time code of a QR for a token.
        case appCode(String)
    }

    /// How long the model retries by itself, and how long a link's code is kept: the code's own life.
    static let lifetime: TimeInterval = 120

    var relayURL: URL
    var purpose: Purpose
    var startedAt: Date
    var hasFailed = false
    var retriedOnActive = false

    var carriesCode: Bool {
        if case .appCode = purpose { true } else { false }
    }
}

extension AppModel {
    /// For an entry point that had nothing to wait for.
    static var nothing: Task<Void, Never> { Task {} }

    private func isFresh(_ pending: PendingContact) -> Bool {
        timing.now().timeIntervalSince(pending.startedAt) < PendingContact.lifetime
    }

    // MARK: First contact

    /// Continue on the welcome screen, or "Add a relay": what was typed → the relay's sign-in screen.
    @discardableResult
    func connect(to address: String) -> Task<Void, Never> {
        notice = nil
        guard let url = RelayAddress.typed(address) else {
            notice = .invalidAddress
            return Self.nothing
        }
        if let known = relay(at: url), hasToken(known) { return select(known) }  // already signed in there
        return contact(PendingContact(relayURL: url, purpose: .signIn(mode: .signIn, email: "", inviteCode: "", resetCode: ""),
                                      startedAt: timing.now()))
    }

    /// Whether the notice gets a Retry button: an address or a code still waits for its relay.
    var canRetryContact: Bool {
        pendingContact != nil
    }

    /// Retry on the notice: the pending address or code once more.
    @discardableResult
    func retryContact() -> Task<Void, Never> {
        guard let pending = pendingContact else { return Self.nothing }
        notice = nil
        return contact(pending, automaticRetry: false)
    }

    /// The scene is active again — the moment iOS's local-network alert closes. A first contact that
    /// failed is tried once more; the sign-in screen gets a fresh Apple nonce.
    @discardableResult
    func sceneBecameActive() -> Task<Void, Never> {
        if var pending = pendingContact {
            if !isFresh(pending) {
                if pending.carriesCode { expireCode() }
            } else if pending.hasFailed, !pending.retriedOnActive {
                pending.retriedOnActive = true
                return contact(pending, automaticRetry: false)
            }
            return Self.nothing
        }
        guard signIn != nil else { return Self.nothing }
        return Task { await refreshChallenge(force: true) }
    }

    func contact(_ pending: PendingContact, automaticRetry: Bool = true) -> Task<Void, Never> {
        contactTask?.cancel()
        pendingContact = pending
        isConnecting = true
        let task = Task {
            await attemptContact(automaticRetry: automaticRetry)
            if !Task.isCancelled { isConnecting = false }  // a newer attempt owns the flag otherwise
        }
        contactTask = task
        return task
    }

    private func expireCode() {
        pendingContact = nil
        notice = .codeExpired
    }

    private func attemptContact(automaticRetry: Bool) async {
        var triesLeft = automaticRetry ? 2 : 1
        while let pending = pendingContact, triesLeft > 0 {
            triesLeft -= 1
            if pending.carriesCode, !isFresh(pending) { return expireCode() }
            do {
                return try await reach(pending)
            } catch {
                if isCancellation(error) { return }
                guard let failure = error as? URLError else { return }  // `reach` has said everything else itself
                pendingContact?.hasFailed = true
                notice = .unreachable(pending.relayURL, failure)
                // No Wi-Fi and "the alert is still on screen" look the same: one more try, a little later.
                guard triesLeft > 0, RelayAddress.isLocal(pending.relayURL), isFresh(pending),
                      (try? await Task.sleep(for: timing.firstContactRetry)) != nil else { return }
            }
        }
    }

    /// One attempt. Throws only what "the relay could not be reached" looks like (a `URLError`) or
    /// a cancel; every other outcome is shown here.
    private func reach(_ pending: PendingContact) async throws {
        switch pending.purpose {
        case .signIn(let mode, let email, let inviteCode, let resetCode):
            let found: (url: URL, health: Health)
            do {
                found = try await greet(pending.relayURL)
            } catch {
                if isCancellation(error) || error is URLError { throw error }
                pendingContact = nil  // something answered, and it is not a relay: nothing to retry
                notice = .notARelay(host: RelayAddress.host(of: pending.relayURL) ?? pending.relayURL.absoluteString)
                return
            }
            var state = SignInState(relayURL: found.url, name: found.health.name, kind: found.health.kind)
            if state.name.isEmpty { state.name = state.host }
            do {
                state.config = try await RelayClient(baseURL: found.url, token: nil, transport: environment.transport).authConfig()
            } catch {
                if isCancellation(error) || error is URLError { throw error }
                // 401 / 404 / 405: a relay without accounts. Anything else (the front door's 502 while
                // the Python relay is down, a body that is not the contract) is not "pairing only".
                guard [401, 404, 405].contains((error as? RelayError)?.status ?? 0) else {
                    notice = .accountServiceDown
                    return
                }
                state.pairingOnly = true
            }
            state.mode = mode
            state.email = email
            state.inviteCode = inviteCode
            state.resetCode = resetCode
            signIn = state
            pendingContact = nil
            notice = nil
            await refreshChallenge(force: true)

        case .appCode(let code):
            let client = RelayClient(baseURL: pending.relayURL, token: nil, transport: environment.transport)
            let result: AuthResult
            do {
                result = try await client.exchange(code: code)
            } catch {
                if isCancellation(error) || error is URLError { throw error }  // not answered: the code stays
                if case .api(_, let reason, _, _)? = error as? RelayError {
                    pendingContact = nil  // the relay has looked at the code: it is spent
                    notice = reason == "code_invalid" ? .codeExpired : .refused(SignInError(error))
                } else {
                    notice = .accountServiceDown  // the front door answered for it: the code is still good
                }
                return
            }
            let health = try? await client.health().health
            let host = RelayAddress.host(of: pending.relayURL) ?? pending.relayURL.absoluteString
            await finishSignIn(result, at: pending.relayURL, name: health?.name ?? host, kind: health?.kind ?? "mac")
        }
    }

    /// `GET /healthz`. A bare name that is not found ("my-mac") is tried once more as "my-mac.local":
    /// what `scutil --get LocalHostName` prints lacks the suffix.
    private func greet(_ url: URL) async throws -> (url: URL, health: Health) {
        do {
            return (url, try await RelayClient(baseURL: url, token: nil, transport: environment.transport).health().health)
        } catch {
            guard !isCancellation(error), let failure = error as? URLError,
                  failure.code == .cannotFindHost || failure.code == .dnsLookupFailed,
                  let local = RelayAddress.withLocalSuffix(url) else { throw error }
            do {
                return (local, try await RelayClient(baseURL: local, token: nil, transport: environment.transport).health().health)
            } catch let second {
                if isCancellation(second) { throw second }
                throw second is URLError ? error : second  // the notice names what was typed
            }
        }
    }

    // MARK: The sign-in screen

    /// The sign-in screen is on screen (`.task(id: model.signIn?.relayURL)`): ask the relay what it
    /// offers when that is not known yet, and fetch the nonce for Apple when it is missing or old.
    @discardableResult
    func signInAppeared() -> Task<Void, Never> {
        showSignInIfSignedOut()
        return Task {
            await loadSignInConfig()
            await refreshChallenge(force: false)
        }
    }

    /// "Use another relay" / Cancel: leave the sign-in. With a relay that still has no token the
    /// screen stays, for that relay.
    func cancelSignIn() {
        contactTask?.cancel()
        isConnecting = false
        pendingContact = nil
        signIn = nil
        showSignInIfSignedOut()
    }

    private func loadSignInConfig() async {
        guard let state = signIn, state.config == nil, !state.pairingOnly, !state.isLoading else { return }
        signIn?.isLoading = true
        signIn?.error = nil
        var config: AuthConfig?
        var problem: SignInError?
        var pairingOnly = false
        do {
            config = try await RelayClient(baseURL: state.relayURL, token: nil, transport: environment.transport).authConfig()
        } catch {
            if isCancellation(error) {
                if signIn?.relayURL == state.relayURL { signIn?.isLoading = false }
                return
            }
            if [401, 404, 405].contains((error as? RelayError)?.status ?? 0) {
                pairingOnly = true
            } else {
                problem = SignInError(error)
            }
        }
        guard signIn?.relayURL == state.relayURL else { return }  // the user moved on meanwhile
        signIn?.config = config
        signIn?.pairingOnly = pairingOnly
        signIn?.error = problem
        signIn?.isLoading = false
    }

    /// The relay's nonce for Sign in with Apple lives ten minutes and works once: fetched when the
    /// screen appears, again when older than eight minutes, on return to the foreground and after
    /// each attempt. Without one the Apple button waits (`signIn.challenge == nil`).
    func refreshChallenge(force: Bool) async {
        guard let state = signIn, state.offersApple else { return }
        if !force, let challenge = state.challenge, timing.now().timeIntervalSince(challenge.fetchedAt) < 8 * 60 { return }
        var fresh: SignInState.Challenge?
        do {
            let reply = try await RelayClient(baseURL: state.relayURL, token: nil, transport: environment.transport).authChallenge()
            fresh = SignInState.Challenge(nonce: reply.nonce, hash: SignInSupport.nonceHash(reply.nonce), fetchedAt: timing.now())
        } catch {
            if isCancellation(error) { return }
        }
        guard signIn?.relayURL == state.relayURL else { return }
        signIn?.challenge = fresh
    }

    /// One sign-in attempt on the relay of the sign-in screen: busy while it runs, the token stored
    /// when it succeeds, the error under the form when it does not. A cancel says nothing.
    /// `work` returns nil when the attempt ended without a result and without an error.
    private func attemptSignIn(provider: String = "", email: String = "", inReset: Bool = false,
                               _ work: @escaping @MainActor (SignInState, RelayClient) async throws -> AuthResult?) -> Task<Void, Never> {
        guard let state = signIn, !state.isBusy else { return Self.nothing }
        signIn?.isBusy = true
        signIn?.error = nil
        notice = nil
        let client = RelayClient(baseURL: state.relayURL, token: nil, transport: environment.transport)
        return Task {
            var problem: SignInError?
            do {
                if let result = try await work(state, client) {
                    return await finishSignIn(result, at: state.relayURL, name: state.name, kind: state.kind)
                }
            } catch {
                if !isCancellation(error) { problem = SignInError(error, provider: provider, email: email, inReset: inReset) }
            }
            guard signIn?.relayURL == state.relayURL else { return }
            signIn?.isBusy = false
            signIn?.error = problem
        }
    }

    private func refuse(_ error: SignInError) -> Task<Void, Never> {
        signIn?.error = error
        return Self.nothing
    }

    /// A sign-in succeeded: the relay is saved (or updated, matched by its address), its token
    /// stored, it becomes the active relay and its session is opened.
    func finishSignIn(_ result: AuthResult, at url: URL, name: String, kind: String) async {
        var relay = relay(at: url) ?? RelayProfile(name: name, kind: kind, baseURL: url)
        relay.name = name
        relay.kind = kind
        if let index = relays.firstIndex(where: { $0.id == relay.id }) {
            relays[index] = relay
        } else {
            relays.append(relay)
        }
        setToken(result.token, for: relay.id)
        role = .scanner
        activeRelayID = relay.id
        pause()
        resetSession()
        account = result.account
        signIn = nil
        pendingContact = nil
        notice = nil
        await prepare()
    }

    // MARK: Email and password

    @discardableResult
    func signInWithEmail(_ email: String, password: String) -> Task<Void, Never> {
        guard let email = SignInRules.email(email) else { return refuse(.invalidEmail) }
        guard !password.isEmpty else { return refuse(.missingPassword) }
        return attemptSignIn { _, client in try await client.signIn(email: email, password: password) }
    }

    @discardableResult
    func signUp(name: String, email: String, password: String, inviteCode: String) -> Task<Void, Never> {
        guard let name = SignInRules.name(name) else { return refuse(.invalidName) }
        guard let email = SignInRules.email(email) else { return refuse(.invalidEmail) }
        if let problem = Self.problem(with: password, email: email) { return refuse(problem) }
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return refuse(.missingInviteCode) }
        return attemptSignIn { _, client in
            try await client.signUp(name: name, email: email, password: password, inviteCode: code)
        }
    }

    /// "Forgot password?": the reset code printed on the Mac, and the new password.
    @discardableResult
    func resetPassword(email: String, code: String, newPassword: String) -> Task<Void, Never> {
        guard let email = SignInRules.email(email) else { return refuse(.invalidEmail) }
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return refuse(.missingResetCode) }
        if let problem = Self.problem(with: newPassword, email: email) { return refuse(problem) }
        return attemptSignIn(email: email, inReset: true) { _, client in
            try await client.resetPassword(email: email, code: code, newPassword: newPassword)
        }
    }

    static func problem(with password: String, email: String?) -> SignInError? {
        switch SignInRules.passwordProblem(password, email: email) {
        case .tooShort, .sameAsEmail: .weakPassword
        case .tooLong: .passwordTooLong
        case nil: nil
        }
    }

    // MARK: Apple

    /// The system sheet returned an identity token made with `signIn.challenge.hash` as its nonce.
    /// The token goes to the relay and nowhere else; Apple's authorization code is never asked for.
    @discardableResult
    func signInWithApple(identityToken: String, name: String, inviteCode: String = "") -> Task<Void, Never> {
        guard let challenge = signIn?.challenge else { return refuse(.notVerified) }
        let given = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !given.isEmpty, signIn?.appleName.isEmpty == true { signIn?.appleName = given }
        let name = signIn?.appleName ?? ""
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        signIn?.challenge = nil  // a nonce works once: the button waits for the next one
        let attempt = attemptSignIn(provider: "Apple") { _, client in
            try await client.signInWithApple(identityToken: identityToken, nonce: challenge.nonce,
                                             name: name.isEmpty ? nil : name, inviteCode: code.isEmpty ? nil : code)
        }
        return Task {
            await attempt.value
            await refreshChallenge(force: true)
        }
    }

    /// The system sheet failed. A cancel says nothing; anything else is, on an app installed with a
    /// free Apple ID, the missing capability.
    @discardableResult
    func appleSignInFailed(canceled: Bool) -> Task<Void, Never> {
        if !canceled { signIn?.error = .appleUnavailable }
        return Task { await refreshChallenge(force: true) }
    }

    // MARK: Google and the relay's page

    /// `present` shows the system web sign-in sheet at `url` and returns the address it came back
    /// to (its scheme is `callbackScheme`); it throws `CancellationError` when the user closed it.
    /// Authorization code + PKCE + state + nonce; only Google's ID token is read, and only passed on.
    @discardableResult
    func signInWithGoogle(inviteCode: String = "",
                          present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL) -> Task<Void, Never> {
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let transport = environment.transport
        return attemptSignIn(provider: "Google") { state, client in
            guard let clientID = state.config?.googleClientId else { throw SignInFailure(.providerOff) }
            let nonce = try await client.authChallenge().nonce
            guard let google = GoogleSignIn(clientID: clientID, nonce: nonce) else { throw SignInFailure(.providerOff) }
            let callback = try await present(google.authorizationURL, google.callbackScheme)
            switch google.reply(from: callback) {
            case .refused: return nil  // the user said no on Google's page
            case .invalid: throw SignInFailure(.googleFailed)
            case .code(let authorizationCode):
                let reply: (data: Data, http: HTTPURLResponse)
                do {
                    reply = try await transport.data(for: google.tokenRequest(code: authorizationCode))
                } catch {
                    if isCancellation(error) { throw error }
                    throw SignInFailure(.googleFailed)  // Google's server, not the relay: "offline" would name the wrong one
                }
                guard reply.http.statusCode == 200, let idToken = GoogleSignIn.idToken(inTokenReply: reply.data) else {
                    throw SignInFailure(.googleFailed)
                }
                return try await client.signInWithGoogle(idToken: idToken, nonce: nonce, inviteCode: code.isEmpty ? nil : code)
            }
        }
    }

    /// The relay's own page in the web sign-in sheet (that is where a passkey works), then the
    /// one-time code it hands back, exchanged with the PKCE verifier of this attempt.
    @discardableResult
    func signInWithPasskey(present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL) -> Task<Void, Never> {
        attemptSignIn { state, client in
            guard let page = PasskeySignIn(relay: state.relayURL) else { throw SignInFailure(.pageFailed) }
            let callback = try await present(page.url, PasskeySignIn.callbackScheme)
            guard case .code(let code) = page.reply(from: callback) else { throw SignInFailure(.pageFailed) }
            return try await client.exchange(code: code, verifier: page.verifier)
        }
    }
}

/// A sign-in that failed on this phone's side, with its sentence already chosen.
struct SignInFailure: Error, Sendable {
    let reason: SignInError

    init(_ reason: SignInError) {
        self.reason = reason
    }
}
