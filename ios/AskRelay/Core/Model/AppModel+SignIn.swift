//  AppModel+SignIn.swift — signing in to the relay of the sign-in screen: email and password, Apple,
//  Google, the relay's own page (passkeys). Reaching that relay first is in AppModel+FirstContact.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension AppModel {
    // MARK: The sign-in screen

    /// Gets the sign-in screen ready, when it appears (`.task(id: model.signIn?.relayURL)`) and on its Retry.
    ///
    /// Asks the relay what it offers when that is not known yet, and fetches the nonce for Apple when it is missing or
    /// old.
    ///
    /// - Returns: `Task<Void, Never>`, ends when both are there, or the reason is on the screen.
    @discardableResult
    func signInAppeared() -> Task<Void, Never> {
        showSignInIfSignedOut()
        return Task {
            await loadSignInConfig()
            await refreshChallenge(force: false)
        }
    }

    /// Leaves the sign-in: Cancel. With a relay that still has no token the screen stays, for
    /// that relay.
    func cancelSignIn() {
        contactTask?.cancel()
        isConnecting = false
        pendingContact = nil
        signIn = nil
        showSignInIfSignedOut()
    }

    /// Asks the relay what it offers, into `signIn`. Does nothing when that is known, or already being asked.
    ///
    /// A 401, 404 or 405 is a relay without accounts (`pairingOnly`). Any other failure is put under the form.
    private func loadSignInConfig() async {
        guard let state = signIn, state.config == nil, !state.pairingOnly, !state.isLoading else { return }
        signIn?.isLoading = true
        signIn?.error = nil
        var config: AuthConfig?
        var problem: SignInError?
        var pairingOnly = false
        do {
            config = try await RelayClient(baseURL: state.relayURL, token: nil, transport: environment.transport)
                .authConfig()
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

    /// Fetches the relay's nonce for Sign in with Apple, where that is offered.
    ///
    /// It lives ten minutes and works once: fetched when the screen appears, again when older than eight minutes, on
    /// return to the foreground and after each attempt. Without one the Apple button waits (`signIn.challenge == nil`).
    ///
    /// - Parameter force: `Bool`, true to replace one that is still young.
    func refreshChallenge(force: Bool) async {
        guard let state = signIn, state.offersApple else { return }
        if !force, let challenge = state.challenge, timing.now().timeIntervalSince(challenge.fetchedAt) < 8 * 60 {
            return
        }
        var fresh: SignInState.Challenge?
        do {
            let reply = try await RelayClient(baseURL: state.relayURL, token: nil, transport: environment.transport)
                .authChallenge()
            fresh = SignInState.Challenge(
                nonce: reply.nonce, hash: SignInSupport.nonceHash(reply.nonce), fetchedAt: timing.now())
        } catch {
            if isCancellation(error) { return }
        }
        guard signIn?.relayURL == state.relayURL else { return }
        signIn?.challenge = fresh
    }

    /// Makes one sign-in attempt on the relay of the sign-in screen, one at a time.
    ///
    /// Busy while it runs, the token stored when it succeeds, the error under the form when it does not. A cancel says
    /// nothing.
    ///
    /// - Parameters:
    ///   - provider: `String`, who the user signs in with ("Apple", "Google"), for the error.
    ///   - email: `String`, the account a reset is for, for the error.
    ///   - inReset: `Bool`, whether a refused code is a reset code.
    ///   - work: `@escaping @MainActor (SignInState, RelayClient) async throws -> AuthResult?`, the attempt itself. nil
    ///     when it ended without a result and without an error.
    /// - Returns: `Task<Void, Never>`, ends when the session is open, or the error on the screen.
    private func attemptSignIn(
        provider: String = "", email: String = "", inReset: Bool = false,
        _ work: @escaping @MainActor (SignInState, RelayClient) async throws -> AuthResult?
    ) -> Task<Void, Never> {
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
                if !isCancellation(error) {
                    problem = SignInError(error, provider: provider, email: email, inReset: inReset)
                }
            }
            guard signIn?.relayURL == state.relayURL else { return }
            signIn?.isBusy = false
            signIn?.error = problem
        }
    }

    /// Puts an error under the form without asking the relay.
    ///
    /// - Parameter error: `SignInError`, what is wrong with what was typed.
    /// - Returns: `Task<Void, Never>`, nothing to wait for.
    private func refuse(_ error: SignInError) -> Task<Void, Never> {
        signIn?.error = error
        return Self.nothing
    }

    /// Keeps a sign-in that succeeded: the relay is saved (or updated, matched by its address), its token stored, it
    /// becomes the active relay and its session is opened.
    ///
    /// - Parameters:
    ///   - result: `AuthResult`, the token and the account.
    ///   - url: `URL`, the relay's base URL.
    ///   - name: `String`, what the relay calls itself.
    ///   - kind: `String`, "mac", "ipad" or "iphone".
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

    /// Signs in with email and password.
    ///
    /// - Parameters:
    ///   - email: `String`, as typed.
    ///   - password: `String`, as typed. Only an empty one is refused here: the rules are for new passwords.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
    @discardableResult
    func signInWithEmail(_ email: String, password: String) -> Task<Void, Never> {
        guard let email = SignInRules.email(email) else { return refuse(.invalidEmail) }
        guard !password.isEmpty else { return refuse(.missingPassword) }
        return attemptSignIn { _, client in try await client.signIn(email: email, password: password) }
    }

    /// Creates an account and signs in to it. A field that breaks the relay's rules is refused here, without a request.
    ///
    /// - Parameters:
    ///   - name: `String`, as typed.
    ///   - email: `String`, as typed.
    ///   - password: `String`, as typed, see `SignInRules.passwordProblem`.
    ///   - inviteCode: `String`, as typed, or filled in by a link.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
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

    /// Sets a new password with the reset code printed on the Mac, and signs in: "Forgot password?".
    ///
    /// - Parameters:
    ///   - email: `String`, as typed, or filled in by a link.
    ///   - code: `String`, as typed, or filled in by a link.
    ///   - newPassword: `String`, as typed.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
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

    /// Says what is wrong with a new password, in the words of the sign-in form.
    ///
    /// - Parameters:
    ///   - password: `String`, as typed.
    ///   - email: `String?`, which may not be the password. nil for an account without one.
    /// - Returns: `SignInError?`, nil when the relay will take it.
    static func problem(with password: String, email: String?) -> SignInError? {
        switch SignInRules.passwordProblem(password, email: email) {
        case .tooShort, .sameAsEmail: .weakPassword
        case .tooLong: .passwordTooLong
        case nil: nil
        }
    }

    // MARK: Apple

    /// Signs in with the identity token of the system sheet, made with `signIn.challenge.hash` as its nonce.
    ///
    /// The token goes to the relay and nowhere else; Apple's authorization code is never asked for.
    ///
    /// - Parameters:
    ///   - identityToken: `String`
    ///   - name: `String`, empty unless this is Apple's first time: kept in `signIn.appleName` until a sign-in
    ///     succeeds.
    ///   - inviteCode: `String`, for a new account, else empty.
    /// - Returns: `Task<Void, Never>`, ends when the attempt is over and the next nonce there.
    @discardableResult
    func signInWithApple(identityToken: String, name: String, inviteCode: String = "") -> Task<Void, Never> {
        guard let challenge = signIn?.challenge else { return refuse(.notVerified) }
        let given = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !given.isEmpty, signIn?.appleName.isEmpty == true { signIn?.appleName = given }
        let name = signIn?.appleName ?? ""
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        signIn?.challenge = nil  // a nonce works once: the button waits for the next one
        let attempt = attemptSignIn(provider: "Apple") { _, client in
            try await client.signInWithApple(
                identityToken: identityToken, nonce: challenge.nonce,
                name: name.isEmpty ? nil : name, inviteCode: code.isEmpty ? nil : code)
        }
        return Task {
            await attempt.value
            await refreshChallenge(force: true)
        }
    }

    /// The system sheet failed: says why, and fetches the next nonce.
    ///
    /// - Parameter canceled: `Bool`, the user closed it: nothing is said. Anything else is, on an app installed with a
    ///   free Apple ID, the missing capability.
    /// - Returns: `Task<Void, Never>`, ends when the nonce is there.
    @discardableResult
    func appleSignInFailed(canceled: Bool) -> Task<Void, Never> {
        if !canceled { signIn?.error = .appleUnavailable }
        return Task { await refreshChallenge(force: true) }
    }

    // MARK: Google and the relay's page

    /// Signs in with Google, in the system web sign-in sheet.
    ///
    /// Authorization code + PKCE + state + nonce; only Google's ID token is read, and only passed on.
    ///
    /// - Parameters:
    ///   - inviteCode: `String`, for a new account, else empty.
    ///   - present: `@escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL`, shows the sheet
    ///     at `url` and returns the address it came back to (its scheme is `callbackScheme`). It throws
    ///     `CancellationError` when the user closed the sheet.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
    @discardableResult
    func signInWithGoogle(
        inviteCode: String = "",
        present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL
    ) -> Task<Void, Never> {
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
                    // Google's server, not the relay: "offline" would name the wrong one.
                    throw SignInFailure(.googleFailed)
                }
                guard reply.http.statusCode == 200, let idToken = GoogleSignIn.idToken(inTokenReply: reply.data) else {
                    throw SignInFailure(.googleFailed)
                }
                return try await client.signInWithGoogle(
                    idToken: idToken, nonce: nonce, inviteCode: code.isEmpty ? nil : code)
            }
        }
    }

    /// Signs in on the relay's own page in the web sign-in sheet (that is where a passkey works).
    ///
    /// The page hands back a one-time code, exchanged with the PKCE verifier of this attempt.
    ///
    /// - Parameter present: `@escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL`, the same
    ///   sheet as for `signInWithGoogle`.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
    @discardableResult
    func signInWithPasskey(present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL)
        -> Task<Void, Never>
    {
        attemptSignIn { state, client in
            guard let page = PasskeySignIn(relay: state.relayURL) else { throw SignInFailure(.pageFailed) }
            let callback = try await present(page.url, PasskeySignIn.callbackScheme)
            guard case .code(let code) = page.reply(from: callback) else { throw SignInFailure(.pageFailed) }
            return try await client.exchange(code: code, verifier: page.verifier)
        }
    }
}
