//  AppModel+SignIn.swift — signing in to the relay of the sign-in screen: email and password, Apple,
//  Google, the relay's own page (passkeys, and what it offers to everyone). Reaching that relay first is
//  in AppModel+FirstContact.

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
    /// For a saved relay without a token this is where the two questions go out. `loadSignInConfig` is first, because
    /// its answer also says whether the relay offers Apple, and only then does `refreshChallenge` send anything. After
    /// a typed address, an invite or a reset link `reach` has asked already, and `loadSignInConfig` finds the answer in
    /// `signIn`. The task belongs to the model and goes on when the screen goes away: both steps therefore check,
    /// before they write, that their relay is still the one on screen.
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
    ///
    /// The Cancel button of `SignInView` calls it, and that button is there only for a relay that is not saved yet. A
    /// first contact that is still trying is stopped through `contactTask`. With `signIn` empty, `AppModel.route` leads
    /// back to the tabs or to the welcome screen. A sign-in whose request has left already is not called back: if the
    /// relay says yes, `finishSignIn` signs the phone in all the same.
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
    ///
    /// `signInAppeared` runs it before `refreshChallenge`. On a Mac `auth_config` in the Python relay answers, and no
    /// token is needed for the question. The main actor, where the model and the screens live, is free while the reply
    /// is on its way, and `SignInView` shows a spinner because of `isLoading`. The answer then decides which buttons
    /// and fields that screen draws.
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
    /// `reach` calls it at a first contact, `signInAppeared` for the screen, `sceneBecameActive` on the return to the
    /// app, `signInWithApple` and `appleSignInFailed` after a try. `challenge` in the Python relay makes this random
    /// text and signs it, but stores nothing, so one that is never used does no harm. Until the tap it waits in
    /// `signIn.challenge`: the hash then goes into Apple's sheet, and the nonce itself to the relay, together with
    /// Apple's token. Two of these requests can be under way at the same time, and the later reply stays. When the
    /// relay does not answer, no message appears: the grey button is the only sign.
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
    /// `signInWithEmail`, `signUp`, `resetPassword`, `signInWithApple`, `signInWithGoogle` and `signInOnPage` all come
    /// through here, each with its own requests in `work`. `isBusy` is set before the task begins, in the same step on
    /// the main actor, so a second tap finds it and gets a task that is over at once. The task runs on the main actor
    /// too, but leaves it free while it waits for the relay or for a web sheet, and the screen goes on drawing. When
    /// the relay has said yes, `finishSignIn` keeps the token and takes the sign-in screen away, so there is nothing to
    /// tidy up here. A refusal becomes a `SignInError`, which `SignInView` shows in `statusRows`, unless the user has
    /// turned to another relay meanwhile.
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
    /// `signInWithEmail`, `signUp` and `resetPassword` stop here when a field cannot be right, and `signInWithApple`
    /// when there is no nonce. `attemptSignIn` is not reached then, so no button turns grey and no request leaves the
    /// phone. `SignInView` shows the sentence at once, and it stays until the next try.
    ///
    /// - Parameter error: `SignInError`, what is wrong with what was typed.
    /// - Returns: `Task<Void, Never>`, nothing to wait for.
    private func refuse(_ error: SignInError) -> Task<Void, Never> {
        signIn?.error = error
        return Self.nothing
    }

    /// Keeps a sign-in that succeeded: the relay is saved (or updated, matched by its address), its token stored, it
    /// becomes the active relay, which ends direct mode, and its session is opened.
    ///
    /// Two ways lead here: `attemptSignIn` when one of the ways in on the sign-in screen has worked, and `reach` when
    /// the code of a QR link has been exchanged. Everything up to the last line happens in one step on the main actor,
    /// without an `await`, so no screen ever sees the new relay without its token. `setToken` puts the token into the
    /// Keychain and into `tokens`. `pause` and `resetSession` clear away what belonged to the relay used until now: its
    /// warm-up calls, its session, its cards. With `signIn` empty, `AppModel.route` names the tabs. `prepare` comes
    /// last: it checks the relay and opens a session while the tabs are on screen already.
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
        isDirect = false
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
    /// `SignInView.submit` calls it. What passes the two checks goes through `attemptSignIn` to `RelayClient.signIn`,
    /// and `email_login` in the Python relay compares the password with the hash it has stored. After too many wrong
    /// ones the relay refuses even the right password for a while, and the line under the form says for how long. A yes
    /// brings the token and the account in one reply, and `finishSignIn` goes on from there.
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
    /// `SignInView.submit` calls it when Create account is chosen. The fields are looked at one after the other, and
    /// only the first mistake is named. Whether a code may be missing is for `SignInState.needsInvite` to say.
    /// `email_signup` in the Python relay checks every field again, writes the account and answers with a token, so the
    /// new user is signed in at once and `finishSignIn` follows as after any sign-in.
    ///
    /// - Parameters:
    ///   - name: `String`, as typed.
    ///   - email: `String`, as typed.
    ///   - password: `String`, as typed, see `SignInRules.passwordProblem`.
    ///   - inviteCode: `String`, as typed, or filled in by a link. Empty where the relay wants none.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
    @discardableResult
    func signUp(name: String, email: String, password: String, inviteCode: String) -> Task<Void, Never> {
        guard let name = SignInRules.name(name) else { return refuse(.invalidName) }
        guard let email = SignInRules.email(email) else { return refuse(.invalidEmail) }
        if let problem = Self.problem(with: password, email: email) { return refuse(problem) }
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty || signIn?.needsInvite == false else { return refuse(.missingInviteCode) }
        return attemptSignIn { _, client in
            try await client.signUp(
                name: name, email: email, password: password, inviteCode: code.isEmpty ? nil : code)
        }
    }

    /// Sets a new password with the reset code printed on the Mac, and signs in: "Forgot password?".
    ///
    /// The code comes from `app.account reset` on the Mac: the user types it, or a link has brought it and
    /// `SignInView.fill` has written it into the field. `SignInView.submit` then calls this, and
    /// `RelayClient.resetPassword` sends the three values to `email_reset` in the Python relay. There the old password
    /// stops working, and with it every token and every passkey of the account, so the other devices have to sign in
    /// again. `attemptSignIn` is told the email and that this is a reset, because a refused code gets a sentence with
    /// the command that makes a new one.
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
    /// `signUp` and `resetPassword` ask it before anything is sent, and hand its answer to `refuse`. `changePassword`
    /// asks it for the account screen and puts the answer on the banner. The counting and comparing is done by
    /// `SignInRules.passwordProblem`; here the result only gets its words, and a password that is too short shares them
    /// with one that equals the email.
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
    /// `SignInView.appleFinished` calls it as soon as Apple's sheet has closed with a token. The nonce is taken out of
    /// `signIn.challenge` before anything is sent, so the button turns grey and no second tap can use it again. `apple`
    /// in the Python relay checks Apple's signature, hashes the nonce and compares the result with the one in the
    /// token. If a new account needs an invite code, the relay refuses first: the user types the code and taps the
    /// button again, and the name that Apple gave only once is still in `signIn.appleName`. A second task waits for the
    /// attempt to end and then calls `refreshChallenge`, which does nothing after a success because the sign-in screen
    /// is gone.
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
    /// `SignInView.appleFinished` comes here when the sheet was closed, when it reports an error, or when its token
    /// cannot be read. The relay has heard nothing of this try. The reason is on screen at once, and the new nonce
    /// follows a moment later in a task of its own: the old one has been in a sheet and is not used again.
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
    /// `SignInView.continueWithGoogle` calls it and lends it the web sheet as `present`, so nothing here knows the
    /// screen, and a test can answer in its place. All steps run one after the other in the task of `attemptSignIn`.
    /// First `RelayClient.authChallenge` brings a nonce from the relay, then `GoogleSignIn` makes the address of
    /// Google's page, and the task waits as long as the sheet is open. `GoogleSignIn.reply` accepts what comes back
    /// only with the `state` of this attempt, a random text that Google has to hand back. The phone then trades the
    /// code at Google's server itself, and only now does the verifier, the secret made for this attempt, leave it. At
    /// the end `google` in the Python relay checks Google's token and answers with a token of its own, the only one
    /// that is kept.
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

    /// Signs in on the relay's own page in the web sign-in sheet: with a passkey, or with what the page offers to
    /// everyone (Google, Apple, an email).
    ///
    /// The page hands back a one-time code, exchanged with the PKCE verifier of this attempt.
    ///
    /// Two buttons lead here by way of `SignInView.signInOnPage`, the one for everyone and the one for a passkey.
    /// `PageSignIn` makes a secret and a `state` for this attempt: the address of the page carries the `state`, but of
    /// the secret only a hash, the challenge. While the task waits, the page works alone inside the sheet. `openForApp`
    /// shows the ways in, `leaveFor` and `cameBack` go to Google or Apple and back, and at the end `backToApp` asks the
    /// relay for a code that is bound to the challenge. The sheet then closes at the address `askrelay://auth`, and
    /// `PageSignIn.reply` checks the `state` before anything is sent. `exchange` in the Python relay gets the code
    /// together with the secret, so whoever has picked up the code alone cannot use it.
    ///
    /// - Parameter present: `@escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL`, the same
    ///   sheet as for `signInWithGoogle`.
    /// - Returns: `Task<Void, Never>`, see `attemptSignIn`.
    @discardableResult
    func signInOnPage(present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL)
        -> Task<Void, Never>
    {
        attemptSignIn { state, client in
            guard let page = PageSignIn(relay: state.relayURL) else { throw SignInFailure(.pageFailed) }
            let callback = try await present(page.url, PageSignIn.callbackScheme)
            guard case .code(let code) = page.reply(from: callback) else { throw SignInFailure(.pageFailed) }
            return try await client.exchange(code: code, verifier: page.verifier)
        }
    }
}
