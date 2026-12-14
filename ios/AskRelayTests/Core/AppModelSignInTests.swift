//  AppModelSignInTests.swift — the typed address, the first contact with a relay, and every way
//  to sign in: email and password, Apple, Google, the relay's page (passkeys).

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// From an address to a signed-in phone, by every way in.
@MainActor
struct AppModelSignInTests {
    let bench = Bench()

    /// A relay that answers `/healthz`, says what it offers, hands out a nonce and opens a session.
    ///
    /// - Parameter config: `String`, the JSON of `GET /v1/auth/config`.
    private func relayOffers(_ config: String = Samples.authConfigEmailOnly) {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(config))
        bench.transport.on("POST", "/v1/auth/challenge", .json(Samples.authChallenge))
        bench.transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
    }

    /// A model on the sign-in screen of the relay at `address`.
    ///
    /// - Parameters:
    ///   - address: `String`, as typed on the welcome screen.
    ///   - config: `String`, what that relay offers, in JSON.
    /// - Returns: `AppModel`.
    private func onSignInScreen(_ address: String = "mac.local", config: String = Samples.authConfigEmailOnly) async
        -> AppModel
    {
        relayOffers(config)
        let model = bench.model()
        await model.connect(to: address).value
        return model
    }

    /// Whether a sign-in has done all of its work: the tabs, the relay, one token in both places and nothing else,
    /// the account, a session.
    ///
    /// - Parameters:
    ///   - model: `AppModel`.
    ///   - url: `URL`, the relay it must be signed in to.
    /// - Returns: `Bool`.
    private func signedInAndPrepared(_ model: AppModel, at url: URL = Bench.mac) -> Bool {
        model.route == .tabs && model.signIn == nil && model.activeRelay?.baseURL == url
            && model.tokens[model.activeRelay?.id ?? UUID()] == Samples.token
            && bench.secrets.all == [StoredState.tokenKey(for: model.activeRelay?.id ?? UUID()): Samples.token]
            && model.account?.name == "Ada Lovelace"
            && bench.bearer(bench.sent("POST", "/v1/sessions").last) == "Bearer \(Samples.token)"
    }

    // MARK: connect(to:)

    /// Two requests without a token, and nothing is stored before a sign-in succeeds.
    @Test func connectAsksTheRelayWhoItIsAndWhatItOffers() async {
        relayOffers()
        let model = bench.model()
        let fired = watchRoute(model)

        let task = model.connect(to: " Mac.local ")
        #expect(model.isConnecting)
        await task.value
        #expect(fired.isSet && model.route == .signIn && !model.isConnecting && model.pendingContact == nil)
        let state = model.signIn
        #expect(
            state?.relayURL == Bench.mac && state?.name == "Studio" && state?.kind == "mac"
                && state?.host == "mac.local")
        #expect(state?.offersEmail == true && state?.pairingOnly == false && state?.mode == .signIn)
        #expect(
            bench.transport.requests.map { $0.url?.absoluteString } == [
                "http://mac.local:8000/healthz", "http://mac.local:8000/v1/auth/config",
            ])
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty && StoredState.relays(in: bench.defaults).isEmpty)
    }

    /// A browser allows passkeys on https only, and over http a password could be read on the way.
    @Test func anHTTPRelayWarnsAndAnHTTPSRelayOffersThePasskey() async {
        let plain = await onSignInScreen("mac.local", config: Samples.authConfig)
        #expect(plain.signIn?.isPlainHTTP == true && plain.signIn?.offersPasskey == false)
        #expect(
            plain.signIn?.httpWarning?.hasPrefix("This relay is not encrypted (http): anyone on this Wi-Fi could read")
                == true)
        #expect(
            plain.signIn?.httpWarning?.hasSuffix(
                "Signing in with Google or Apple also keeps your password off this network.") == true)
        #expect(
            plain.signIn?.passkeyNote?.hasPrefix("Passkeys need an https:// address and this relay is at http://.")
                == true)
        #expect(
            plain.signIn?.missingProvidersNote == nil && plain.signIn?.offersApple == true
                && plain.signIn?.offersGoogle == true)

        let secure = Bench().model()
        secure.signIn = SignInState(relayURL: Bench.secure, name: "Studio", kind: "mac")
        secure.signIn?.config = try? Wire.decoder.decode(AuthConfig.self, from: Data(Samples.authConfigEmailOnly.utf8))
        #expect(
            secure.signIn?.offersPasskey == true && secure.signIn?.httpWarning == nil
                && secure.signIn?.passkeyNote == nil)
        #expect(secure.signIn?.missingProvidersNote?.contains("GOOGLE_CLIENT_ID") == true)
    }

    /// An iPad relay, or an older Mac relay: its QR code is the only way in.
    ///
    /// - Parameter status: `Int`, how such a relay answers `/v1/auth/config`.
    @Test(arguments: [401, 404, 405])
    func aRelayWithoutAccountsIsPairingOnly(status: Int) async {
        bench.transport.on("GET", "/healthz", .json(#"{"ok":true,"name":"iPad de Léa","kind":"ipad"}"#))
        bench.transport.on("GET", "/v1/auth/config", .status(status, detail: "this relay has no such route"))
        let model = bench.model()
        await model.connect(to: "192.168.1.20").value
        #expect(model.route == .signIn && model.signIn?.pairingOnly == true && model.signIn?.config == nil)
        #expect(model.signIn?.kind == "ipad" && model.signIn?.pairingNote != nil && model.notice == nil)
        #expect(model.signIn?.relayURL.absoluteString == "http://192.168.1.20:8000")
    }

    /// A relay that cannot say what it offers just now has accounts all the same.
    ///
    /// The front door answers 502 while the Python relay is down, although `/healthz` says 200: that is not
    /// "pairing only", and nothing is stored.
    ///
    /// - Parameter reply: `FakeTransport.Reply`, what `/v1/auth/config` answers first.
    @Test(arguments: [
        FakeTransport.Reply.status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"),
        .data(Data("Internal Server Error".utf8), status: 500),
        .json(#"{"hello": "world"}"#),
    ])
    func anAccountServiceThatDoesNotAnswerIsNotPairingOnly(reply: FakeTransport.Reply) async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", reply, .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        #expect(model.notice == .accountServiceDown && model.signIn == nil && model.route == .welcome)
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty && model.canRetryContact)

        await model.retryContact().value  // a moment later the Python relay is up
        #expect(
            model.route == .signIn && model.signIn?.offersEmail == true && model.notice == nil && !model.canRetryContact
        )
    }

    /// A router's web page also answers 200: trying again would not help, so there is no Retry.
    @Test func somethingThatIsNotARelayIsSaidSo() async {
        bench.transport.on("GET", "/healthz", .data(Data("<html>router</html>".utf8)))
        let model = bench.model()
        await model.connect(to: "192.168.1.1").value
        #expect(model.notice == .notARelay(host: "192.168.1.1") && model.signIn == nil && !model.canRetryContact)
    }

    /// Refused on the phone, before a name and a password could leave it.
    @Test func anAddressThatIsNoAddressAsksNothing() async {
        let model = bench.model()
        await model.connect(to: "http://user:secret@mac.local").value
        #expect(model.notice == .invalidAddress && bench.transport.requests.isEmpty && model.route == .welcome)
    }

    /// Typed in another case it is still the saved relay: no second row, no second sign-in.
    @Test func theAddressOfARelayThisPhoneIsSignedInToJustSelectsIt() async {
        let (model, relay) = bench.signedIn()
        await model.connect(to: "MAC.local:8000").value
        #expect(model.route == .tabs && model.activeRelay == relay && model.signIn == nil)
        #expect(bench.sent("GET", "/v1/auth/config").isEmpty)
        model.pause()
    }

    // MARK: First contact

    /// iOS itself stops plain http to a public name: the user is told to write https, not to check the Wi-Fi.
    @Test func aTransportSecurityRefusalHasItsOwnNotice() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.appTransportSecurityRequiresSecureConnection)))
        let model = bench.model()
        await model.connect(to: "http://relay.example.com").value
        #expect(
            model.notice?.text
                == "iOS only allows http:// for local names and numeric addresses. Use https:// for relay.example.com.")
        #expect(model.signIn == nil)
    }

    /// The Mac prints its name without the suffix, and people type what they read.
    @Test func aBareNameThatIsNotFoundIsTriedOnceAsLocal() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.cannotFindHost)), .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.connect(to: "my-mac").value
        #expect(bench.sent("GET", "/healthz").map { $0.url?.host } == ["my-mac", "my-mac.local"])
        #expect(model.signIn?.relayURL.absoluteString == "http://my-mac.local:8000" && model.notice == nil)
    }

    /// The ".local" was the app's idea: the notice keeps to the user's word.
    @Test func aNameThatIsNotFoundEitherWayIsNamedAsItWasTyped() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.cannotFindHost)))
        let model = bench.model()
        model.timing.firstContactRetry = .seconds(3600)
        let task = model.connect(to: "my-mac")
        for _ in 0..<500 where model.notice == nil { try? await Task.sleep(for: .milliseconds(1)) }
        #expect(model.notice?.text.hasPrefix("The name my-mac was not found on this network.") == true)
        #expect(bench.sent("GET", "/healthz").map { $0.url?.host } == ["my-mac", "my-mac.local"])
        model.cancelSignIn()  // the pending attempt is dropped while it waits for its retry
        await task.value
        #expect(model.pendingContact == nil && !model.isConnecting)
    }

    /// iOS can fail the app's first local request while its local-network alert is on screen: the second one gets
    /// through, and no notice stays.
    @Test func aFirstRequestThatFailsIsRetriedOnceByItself() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.notConnectedToInternet)), .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        #expect(model.route == .signIn && model.notice == nil && model.pendingContact == nil)
        #expect(bench.sent("GET", "/healthz").count == 2)
    }

    /// Two tries, one more when the app is active again, and from then on only the user's Retry.
    @Test func aRelayThatNeverAnswersLeavesTheAttemptPendingForRetry() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.notConnectedToInternet)))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        #expect(bench.sent("GET", "/healthz").count == 2)  // the attempt, and one retry by itself: no more
        #expect(model.notice == .unreachable(relay: Bench.mac, reason: .noRoute))
        #expect(
            model.notice?.offersSettings == true
                && model.notice?.testURL?.absoluteString == "http://mac.local:8000/healthz")
        #expect(
            model.canRetryContact && model.pendingContact?.relayURL == Bench.mac && !model.isConnecting
                && model.route == .welcome)

        // The alert closes: the scene is active again. Once.
        await model.sceneBecameActive().value
        #expect(bench.sent("GET", "/healthz").count == 3)
        await model.sceneBecameActive().value
        #expect(bench.sent("GET", "/healthz").count == 3)

        // The user allowed it, the relay answers: Retry.
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        await model.retryContact().value  // the failure still queued in the fake relay
        await model.retryContact().value
        #expect(model.route == .signIn && model.notice == nil && !model.canRetryContact)
    }

    /// After two minutes it is no longer iOS's alert: from then on only the user's Retry sends anything.
    @Test func theModelStopsRetryingByItselfAfterTwoMinutes() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.timedOut)))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        bench.advance(seconds: 121)
        await model.sceneBecameActive().value
        // Retry still works: an address does not expire.
        #expect(bench.sent("GET", "/healthz").count == 2 && model.canRetryContact)
    }

    /// No alert of iOS can be behind this failure: one try, then the user's Retry, and the advice is about Tailscale.
    @Test func anAddressThatIsNotLocalIsNotRetriedByItself() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.timedOut)))
        let model = bench.model()
        await model.connect(to: "https://mac.tail1234.ts.net").value
        #expect(bench.sent("GET", "/healthz").count == 1 && model.canRetryContact)
        #expect(
            model.notice?.text == "mac.tail1234.ts.net does not answer on port 443. Is the relay running on the Mac, "
                + "started with HOST=0.0.0.0? Is Tailscale connected on this iPhone?")
    }

    // MARK: Email and password

    /// The whole way in: the email tidied up, the relay saved as the active one, one session opened.
    @Test func anEmailSignInSavesTheRelayStoresTheTokenAndOpensTheSession() async {
        let model = await onSignInScreen()
        bench.transport.on("POST", "/v1/auth/email/login", .json(Samples.authResult))
        let fired = watchRoute(model)

        let task = model.signInWithEmail(" Ada@Example.com ", password: "correct horse")
        #expect(model.signIn?.isBusy == true)
        await task.value
        model.pause()
        #expect(fired.isSet && signedInAndPrepared(model))
        let login = bench.sent("POST", "/v1/auth/email/login").first
        #expect(
            login?.jsonBody == ["email": "ada@example.com", "password": "correct horse"] && bench.bearer(login) == nil)
        #expect(model.relays.map(\.name) == ["Studio"] && model.relays.first?.kind == "mac")
        #expect(
            StoredState.relays(in: bench.defaults) == model.relays
                && StoredState.activeRelayID(in: bench.defaults) == model.activeRelayID)
        #expect(bench.sent("POST", "/v1/sessions").count == 1 && model.status.isOnline && model.provider == "fake")
    }

    /// Matched by address, whatever its case: the same id, and so the same key in the secret store.
    @Test func signingInAgainToAKnownRelayUpdatesItInsteadOfAddingOne() async {
        // Saved by an earlier version as its link spelled it; the token is gone (signed out).
        let old = bench.save(
            RelayProfile(name: "old name", kind: "mac", baseURL: URL(string: "http://Mac.local:8000")!), token: nil)
        relayOffers()
        bench.transport.on("POST", "/v1/auth/email/login", .json(Samples.authResult))
        let model = bench.model()
        await model.signInAppeared().value
        #expect(model.signIn?.offersEmail == true)

        await model.signInWithEmail("ada@example.com", password: "correct horse").value
        model.pause()
        #expect(model.relays.count == 1 && model.relays.first?.id == old.id && model.route == .tabs)
        #expect(bench.secrets.all == [StoredState.tokenKey(for: old.id): Samples.token])
    }

    /// A wrong password, too many tries, no network, no account service: each its own line under the form.
    @Test func aRefusedSignInSaysWhyUnderTheForm() async {
        let model = await onSignInScreen()
        bench.transport.on(
            "POST", "/v1/auth/email/login",
            .status(401, detail: "Wrong email or password.", code: "invalid_credentials"),
            .status(429, detail: "Too many attempts.", code: "too_many_attempts", retryAfter: 600),
            .failure(URLError(.timedOut)),
            .status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"))
        var errors: [SignInError?] = []
        for _ in 0..<4 {
            await model.signInWithEmail("ada@example.com", password: "guess").value
            errors.append(model.signIn?.error)
        }
        #expect(errors == [.wrongCredentials, .tooManyAttempts(minutes: 10), .offline, .accountServiceDown])
        #expect(
            model.route == .signIn && model.signIn?.isBusy == false && bench.secrets.all.isEmpty && model.relays.isEmpty
        )
    }

    /// Eight mistakes in three forms, each named before anything is sent.
    @Test func whatThePhoneCanSeeIsWrongCostsNoRequest() async {
        let model = await onSignInScreen()
        var errors: [SignInError?] = []
        /// Waits for an attempt and keeps the error it left under the form.
        ///
        /// - Parameter task: `Task<Void, Never>`, the attempt.
        func note(_ task: Task<Void, Never>) async {
            await task.value
            errors.append(model.signIn?.error)
        }
        await note(model.signInWithEmail("not an email", password: "x"))
        await note(model.signInWithEmail("ada@example.com", password: ""))
        await note(
            model.signUp(name: " ", email: "ada@example.com", password: "long enough", inviteCode: "ABCDE-12345"))
        await note(model.signUp(name: "Ada", email: "ada@example.com", password: "short", inviteCode: "ABCDE-12345"))
        await note(
            model.signUp(name: "Ada", email: "ada@example.com", password: "ADA@example.com", inviteCode: "ABCDE-12345"))
        await note(model.signUp(name: "Ada", email: "ada@example.com", password: "long enough", inviteCode: "  "))
        await note(model.resetPassword(email: "ada@example.com", code: "", newPassword: "long enough"))
        await note(
            model.resetPassword(
                email: "ada@example.com", code: "ABCDE-12345", newPassword: String(repeating: "x", count: 129)))
        #expect(
            errors == [
                .invalidEmail, .missingPassword, .invalidName, .weakPassword, .weakPassword, .missingInviteCode,
                .missingResetCode, .passwordTooLong,
            ])
        #expect(bench.transport.requests.count == 2)  // healthz and the config, nothing since
    }

    /// A second tap while the first attempt is on its way must not send a second login.
    @Test func oneSignInAtATime() async {
        let model = await onSignInScreen()
        var slow = FakeTransport.Reply.json(Samples.authResult)
        slow.delay = .milliseconds(5)
        bench.transport.on("POST", "/v1/auth/email/login", slow)
        let first = model.signInWithEmail("ada@example.com", password: "correct horse")
        let second = model.signInWithEmail("ada@example.com", password: "correct horse")
        await second.value
        await first.value
        model.pause()
        #expect(bench.sent("POST", "/v1/auth/email/login").count == 1 && model.route == .tabs)
    }

    /// Name and code go out without the spaces around them, and the reply signs in at once.
    @Test func creatingAnAccountSendsTheInviteCode() async {
        let model = await onSignInScreen()
        bench.transport.on("POST", "/v1/auth/email/signup", .json(Samples.authResult, status: 201))
        await model.signUp(
            name: " Ada Lovelace ", email: "ada@example.com", password: "correct horse", inviteCode: " abcde-12345 "
        ).value
        model.pause()
        #expect(
            bench.sent("POST", "/v1/auth/email/signup").first?.jsonBody
                == [
                    "name": "Ada Lovelace", "email": "ada@example.com", "password": "correct horse",
                    "invite_code": "abcde-12345",
                ])
        #expect(signedInAndPrepared(model))
    }

    /// The error carries the email, because the command on the Mac needs it.
    @Test func aPasswordResetSignsInAndASpentCodeSaysWhichCommandMakesANewOne() async {
        let model = await onSignInScreen()
        bench.transport.on(
            "POST", "/v1/auth/email/reset",
            .status(403, detail: "This code is not valid.", code: "code_invalid"), .json(Samples.authResult))
        await model.resetPassword(email: "ada@example.com", code: "ABCDE-12345", newPassword: "a new password").value
        #expect(model.signIn?.error == .resetCodeInvalid(email: "ada@example.com") && model.route == .signIn)

        await model.resetPassword(email: "ada@example.com", code: "FGHJK-67890", newPassword: "a new password").value
        model.pause()
        #expect(
            bench.sent("POST", "/v1/auth/email/reset").last?.jsonBody
                == ["email": "ada@example.com", "code": "FGHJK-67890", "password": "a new password"])
        #expect(signedInAndPrepared(model))
    }

    /// A relay that was only looked at leaves nothing behind.
    @Test func leavingTheSignInScreenGoesBackToWhereTheUserWas() async {
        let model = await onSignInScreen()
        let fired = watchRoute(model)
        model.cancelSignIn()
        #expect(fired.isSet && model.route == .welcome && model.signIn == nil)
    }

    /// Opened without a typed address: it asks until it knows what the relay offers, and not again after that.
    @Test func theSignInScreenOfASavedRelayAsksWhatItOffersAndCanAskAgain() async {
        bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: nil)
        bench.transport.on(
            "GET", "/v1/auth/config", .failure(URLError(.timedOut)),
            .status(502, detail: "the Python relay does not answer"), .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.signInAppeared().value
        #expect(model.signIn?.error == .offline && model.signIn?.config == nil && model.signIn?.pairingOnly == false)
        await model.signInAppeared().value
        #expect(model.signIn?.error == .accountServiceDown && model.signIn?.isLoading == false)
        await model.signInAppeared().value
        #expect(model.signIn?.error == nil && model.signIn?.offersEmail == true)
        await model.signInAppeared().value
        #expect(bench.sent("GET", "/v1/auth/config").count == 3 && bench.sent("GET", "/healthz").isEmpty)
    }

    // MARK: Apple

    /// The relay's reply to `POST /v1/auth/challenge`.
    ///
    /// - Parameter nonce: `String`.
    /// - Returns: `FakeTransport.Reply`, good for ten minutes.
    private func challenge(_ nonce: String) -> FakeTransport.Reply {
        .json(#"{"nonce": "\#(nonce)", "expires_in": 600}"#)
    }

    /// The relay takes a nonce for ten minutes: a screen left open must not offer a dead one.
    @Test func theNonceForAppleIsFetchedWithTheScreenAndKeptFresh() async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfig))
        bench.transport.on(
            "POST", "/v1/auth/challenge", challenge("askrelay-test-nonce"), challenge("nonce-2"), challenge("nonce-3"))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        #expect(model.signIn?.challenge?.nonce == "askrelay-test-nonce")
        // The shared vector.
        #expect(model.signIn?.challenge?.hash == "1262ac261efcc698e471521f27927d2976a0d2ebb7abf695381635d5882f39cf")

        bench.advance(seconds: 7 * 60)
        await model.signInAppeared().value
        #expect(bench.sent("POST", "/v1/auth/challenge").count == 1)  // seven minutes old: still good

        bench.advance(seconds: 61)
        await model.signInAppeared().value
        #expect(bench.sent("POST", "/v1/auth/challenge").count == 2 && model.signIn?.challenge?.nonce == "nonce-2")

        await model.sceneBecameActive().value  // back in the foreground: a new one, whatever its age
        #expect(bench.sent("POST", "/v1/auth/challenge").count == 3 && model.signIn?.challenge?.nonce == "nonce-3")
        #expect(bench.bearer(bench.sent("POST", "/v1/auth/challenge").last) == nil)
    }

    /// Neither the screen nor a return to the app asks for one: there is no button it could serve.
    @Test func aRelayWithoutAppleIsNotAskedForANonce() async {
        let model = await onSignInScreen()
        await model.signInAppeared().value
        await model.sceneBecameActive().value
        #expect(bench.sent("POST", "/v1/auth/challenge").isEmpty && model.signIn?.challenge == nil)
    }

    /// The first attempt wants an invite: the name Apple gave is kept for the second, the nonce is not.
    @Test func signInWithAppleSendsTheTokenTheNonceAndTheNameItGotOnce() async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfig))
        bench.transport.on(
            "POST", "/v1/auth/challenge", challenge("nonce-1"), challenge("nonce-2"), challenge("nonce-3"))
        bench.transport.on("POST", "/v1/sessions", .json(Samples.sessionCreate, status: 201))
        bench.transport.on(
            "POST", "/v1/auth/apple",
            .status(403, detail: "An invite code is needed.", code: "invite_required"), .json(Samples.authResult))
        let model = bench.model()
        await model.connect(to: "mac.local").value

        // Apple gives the name at the first authorisation only; the relay wants an invite code first.
        await model.signInWithApple(identityToken: "apple.identity.token", name: "Ada Lovelace").value
        #expect(model.signIn?.error == .inviteRequired(provider: "Apple") && model.route == .signIn)
        #expect(
            bench.sent("POST", "/v1/auth/apple").first?.jsonBody
                == ["identity_token": "apple.identity.token", "nonce": "nonce-1", "name": "Ada Lovelace"])
        #expect(model.signIn?.challenge?.nonce == "nonce-2")  // a nonce works once: a new one after the attempt

        await model.signInWithApple(identityToken: "apple.identity.token.2", name: "", inviteCode: "ABCDE-12345").value
        model.pause()
        #expect(
            bench.sent("POST", "/v1/auth/apple").last?.jsonBody
                == [
                    "identity_token": "apple.identity.token.2", "nonce": "nonce-2", "name": "Ada Lovelace",
                    "invite_code": "ABCDE-12345",
                ])
        #expect(signedInAndPrepared(model))
        // The identity token went to the relay and is kept nowhere.
        #expect(bench.secrets.all.values.allSatisfy { !$0.contains("apple.identity") })
    }

    /// Both leave a fresh nonce for the next attempt: one that went into a sheet is not used again.
    @Test func aCancelledAppleSheetSaysNothingAndAFailedOneSaysWhy() async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfig))
        bench.transport.on(
            "POST", "/v1/auth/challenge", challenge("nonce-1"), challenge("nonce-2"), challenge("nonce-3"))
        let model = bench.model()
        await model.connect(to: "mac.local").value

        await model.appleSignInFailed(canceled: true).value
        #expect(model.signIn?.error == nil && model.notice == nil && model.signIn?.challenge?.nonce == "nonce-2")
        await model.appleSignInFailed(canceled: false).value
        #expect(model.signIn?.error == .appleUnavailable && model.signIn?.challenge?.nonce == "nonce-3")
    }

    // MARK: Google

    /// Google's access, refresh and ID tokens pass through once: none of them is stored.
    @Test func googleSignInGoesThroughTheSheetAndKeepsOnlyTheRelaysToken() async throws {
        let model = await onSignInScreen(config: Samples.authConfig)
        bench.transport.on(
            "POST", "/token",
            .json(#"{"access_token":"ya29.access","refresh_token":"1//refresh","id_token":"google.id.token"}"#))
        bench.transport.on("POST", "/v1/auth/google", .json(Samples.authResult))
        let shown = Locked<[String]>([])

        await model.signInWithGoogle(inviteCode: " ABCDE-12345 ") { url, scheme in
            shown.value = [url.absoluteString, scheme]
            let state = queryFields(of: url.absoluteString)?["state"] ?? ""
            return URL(string: "\(scheme):/oauth2redirect?state=\(state)&code=4-authorization-code")!
        }.value
        model.pause()

        let page = try #require(queryFields(of: shown.value[0]))
        #expect(shown.value[0].hasPrefix("https://accounts.google.com/o/oauth2/v2/auth?"))
        #expect(shown.value[1] == "com.googleusercontent.apps.1234567890-abcdef0123456789")
        let nonce = "YvO3isSN1QSky91z6rIqgQAAAABrGee_mIO84SEmvSFkDGiSDk6k1A"  // Samples.authChallenge
        #expect(page["nonce"] == SignInSupport.nonceHash(nonce) && page["scope"] == "openid email profile")

        let exchange = try #require(bench.sent("POST", "/token").first)
        #expect(
            exchange.url?.host == "oauth2.googleapis.com" && exchange.bodyText.contains("code=4-authorization-code"))
        #expect(
            bench.sent("POST", "/v1/auth/google").first?.jsonBody
                == ["id_token": "google.id.token", "nonce": nonce, "invite_code": "ABCDE-12345"])
        #expect(signedInAndPrepared(model))  // the secret store holds the relay's token and nothing else
        #expect(
            !"\(bench.defaults.dictionaryRepresentation())".contains("ya29") && !"\(model.relays)".contains("refresh"))
    }

    /// The user changed their mind: not an error, and no code to exchange.
    @Test func closingTheGoogleSheetEndsTheAttemptWithoutAWord() async {
        let model = await onSignInScreen(config: Samples.authConfig)
        await model.signInWithGoogle { _, _ in throw CancellationError() }.value
        #expect(
            model.signIn?.error == nil && model.notice == nil && model.signIn?.isBusy == false && model.route == .signIn
        )
        #expect(bench.sent("POST", "/token").isEmpty && bench.sent("POST", "/v1/auth/google").isEmpty)
    }

    /// A foreign `state` is a failure the user hears about; Google's own "no" to this attempt is not.
    @Test func aRedirectThatIsNotOfThisAttemptIsNeverExchanged() async {
        let model = await onSignInScreen(config: Samples.authConfig)
        await model.signInWithGoogle { _, scheme in
            URL(string: "\(scheme):/oauth2redirect?state=someone-elses-state&code=4-stolen")!
        }.value
        #expect(model.signIn?.error == .googleFailed && model.signIn?.isBusy == false)
        #expect(bench.sent("POST", "/token").isEmpty && bench.sent("POST", "/v1/auth/google").isEmpty)

        // Google said no on its own page (`error=access_denied`): nothing went wrong, nothing to say.
        await model.signInWithGoogle { url, scheme in
            URL(
                string:
                    "\(scheme):/oauth2redirect?state=\(queryFields(of: url.absoluteString)?["state"] ?? "")&error=access_denied"
            )!
        }.value
        #expect(model.signIn?.error == nil && bench.sent("POST", "/token").isEmpty)
    }

    // MARK: The relay's page (passkeys)

    /// The sign-in screen of a relay on https: passkeys are offered there only.
    ///
    /// - Returns: `AppModel`.
    private func onSecureSignInScreen() async -> AppModel {
        await onSignInScreen("https://mac.tail1234.ts.net")
    }

    /// The page has seen the challenge only; the verifier leaves the phone with the code, at the exchange.
    @Test func thePasskeyPageHandsBackACodeThatIsExchangedWithTheVerifier() async throws {
        let model = await onSecureSignInScreen()
        #expect(model.signIn?.offersPasskey == true)
        bench.transport.on("POST", "/v1/auth/exchange", .json(Samples.authResult))
        let shown = Locked<[String]>([])
        let fired = watchRoute(model)

        await model.signInWithPasskey { url, scheme in
            shown.value = [url.absoluteString, scheme]
            let state = queryFields(of: "x?" + (url.fragment ?? ""))?["app_state"] ?? ""
            return URL(string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=\(state)")!
        }.value
        model.pause()

        #expect(shown.value[0].hasPrefix("https://mac.tail1234.ts.net/#app_challenge=") && shown.value[1] == "askrelay")
        let fragment = try #require(queryFields(of: "x?" + shown.value[0].split(separator: "#")[1]))
        let body = try #require(bench.sent("POST", "/v1/auth/exchange").first?.jsonBody)
        #expect(body["code"] == "o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI")
        #expect(SignInSupport.pkceChallenge(for: body["verifier"] ?? "") == fragment["app_challenge"])
        #expect(fired.isSet && signedInAndPrepared(model, at: Bench.secure))
    }

    /// A foreign `state`, a closed sheet, and a code the relay refuses: three endings, two of them errors.
    @Test func aCodeFromAnotherAttemptIsNotExchangedAndAClosedSheetSaysNothing() async {
        let model = await onSecureSignInScreen()
        await model.signInWithPasskey { _, _ in
            URL(
                string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=someone-elses-state-000"
            )!
        }.value
        #expect(model.signIn?.error == .pageFailed && bench.sent("POST", "/v1/auth/exchange").isEmpty)

        await model.signInWithPasskey { _, _ in throw CancellationError() }.value
        #expect(model.signIn?.error == nil && model.notice == nil && model.signIn?.isBusy == false)

        bench.transport.on(
            "POST", "/v1/auth/exchange", .status(403, detail: "This code is not valid.", code: "code_invalid"))
        await model.signInWithPasskey { url, _ in
            let state = queryFields(of: "x?" + (url.fragment ?? ""))?["app_state"] ?? ""
            return URL(string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=\(state)")!
        }.value
        #expect(model.signIn?.error == .pageCodeInvalid && model.route == .signIn && bench.secrets.all.isEmpty)
    }
}
