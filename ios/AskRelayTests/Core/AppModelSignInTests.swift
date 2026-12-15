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
    /// `onSignInScreen` calls it, and so do the tests that make their model themselves. It scripts the routes a phone
    /// meets between a typed address and an open session: `/healthz`, the ways in, a nonce for Apple and a new session.
    /// The route of the sign-in itself is left to each test. Nothing is sent here: the replies wait in `FakeTransport`
    /// until the model asks.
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
    /// Most tests of a way in begin with it. After `relayOffers` it starts the app with `Bench.model` and waits until
    /// the task of `AppModel.connect` is over, so `signIn` holds what the relay offers and nothing is saved yet. The
    /// phone has asked `/healthz` and `/v1/auth/config` by then, and for a nonce where the relay offers Apple.
    /// `SignInView` is not there: each test calls the functions of the model that its buttons would call.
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
    /// The tests whose sign-in succeeds end with it, after `AppModel.pause` has stopped the warm-up. Every reply they
    /// script is `Samples.authResult`, which is why one token and one name do for all of them. The last condition reads
    /// the request that opened the session: it carries the new token, so `prepare` ran after `setToken`. The test wraps
    /// the answer in its own `#expect`, which then points at the line of that test when it fails.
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
    ///
    /// `relayOffers` scripts the relay, and `watchRoute` stands in for SwiftUI before an address with spaces and a
    /// capital letter is typed. `isConnecting` is true the moment `AppModel.connect` returns, before its task has run,
    /// and that is what keeps Continue grey. After the task the sign-in state is made of the two replies, and the list
    /// of requests holds exactly those two, at the tidied address. The last check finds nothing in the model, the
    /// secrets or the stored relays: a relay is kept only once a sign-in has worked.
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
    ///
    /// Two models are compared. The first reaches `mac.local` over http, with every way in on offer; the second gets
    /// its `SignInState` by hand, with an https address and only email and passkeys. Nobody signs in: the test reads
    /// the computed values from which `SignInView` draws its rows. Over http the passkey gives way to `passkeyNote` and
    /// the warning appears, over https it is the other way round. Only the second relay lacks Apple and Google, so only
    /// it names the setting that is missing on the Mac.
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
    /// Swift Testing runs it once for each status. The fake relay calls itself an iPad at `/healthz` and refuses the
    /// question about its ways in. `AppModel.reach` takes that for a relay without accounts and opens the sign-in
    /// screen all the same, with only `pairingNote` to show and no notice, because nothing has failed. The last check
    /// is about the typed number: `RelayAddress.typed` gave it http and the port 8000.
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
    /// It runs once for each of three bad replies, and behind each one the script puts the good answer.
    /// `AppModel.reach` puts `accountServiceDown` on the banner and keeps the address in `pendingContact`, so the
    /// banner offers Retry. `AppModel.retryContact` sends the same address again, and the second reply opens the
    /// sign-in screen without the address being typed twice.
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
    ///
    /// `/healthz` answers with the web page of a router, and `RelayClient.health` finds no relay in it.
    /// `AppModel.reach` drops the contact at once: there is no Retry, since another try would bring the same page. The
    /// notice names the address as it was typed, and no sign-in screen opens.
    @Test func somethingThatIsNotARelayIsSaidSo() async {
        bench.transport.on("GET", "/healthz", .data(Data("<html>router</html>".utf8)))
        let model = bench.model()
        await model.connect(to: "192.168.1.1").value
        #expect(model.notice == .notARelay(host: "192.168.1.1") && model.signIn == nil && !model.canRetryContact)
    }

    /// Refused on the phone, before a name and a password could leave it.
    ///
    /// Nothing is scripted, so any request would show up in the list. `RelayAddress.typed` refuses an address with a
    /// name and a password in it, and `AppModel.connect` stops before `contact`. The empty list at the end proves that
    /// what was typed never left the phone.
    @Test func anAddressThatIsNoAddressAsksNothing() async {
        let model = bench.model()
        await model.connect(to: "http://user:secret@mac.local").value
        #expect(model.notice == .invalidAddress && bench.transport.requests.isEmpty && model.route == .welcome)
    }

    /// Typed in another case it is still the saved relay: no second row, no second sign-in.
    ///
    /// `Bench.signedIn` stores the relay with a token and scripts `/healthz` and the session. `AppModel.connect` finds
    /// the relay with `relay(at:)`, although it is typed in capitals and with its port, and calls `select` in place of
    /// a first contact. `/v1/auth/config` is never asked, so no sign-in has begun. `AppModel.pause` at the end stops
    /// the warm-up calls that `prepare` has started.
    @Test func theAddressOfARelayThisPhoneIsSignedInToJustSelectsIt() async {
        let (model, relay) = bench.signedIn()
        await model.connect(to: "MAC.local:8000").value
        #expect(model.route == .tabs && model.activeRelay == relay && model.signIn == nil)
        #expect(bench.sent("GET", "/v1/auth/config").isEmpty)
        model.pause()
    }

    // MARK: First contact

    /// iOS itself stops plain http to a public name: the user is told to write https, not to check the Wi-Fi.
    ///
    /// The fake transport throws the error with which iOS refuses plain http to a public name. `Notice.unreachable`
    /// knows it by its number and chooses the sentence about https, not the one about the Wi-Fi. The sign-in screen
    /// does not come up.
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
    ///
    /// The script fails the first `/healthz` as a name that cannot be found and answers the second. `AppModel.greet`
    /// makes that second try itself, within the same attempt, with the address of `RelayAddress.withLocalSuffix`. The
    /// hosts of the two requests show the order, and the sign-in screen belongs to the address that answered.
    @Test func aBareNameThatIsNotFoundIsTriedOnceAsLocal() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.cannotFindHost)), .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.connect(to: "my-mac").value
        #expect(bench.sent("GET", "/healthz").map { $0.url?.host } == ["my-mac", "my-mac.local"])
        #expect(model.signIn?.relayURL.absoluteString == "http://my-mac.local:8000" && model.notice == nil)
    }

    /// The ".local" was the app's idea: the notice keeps to the user's word.
    ///
    /// Every `/healthz` fails, and the pause of `attemptContact` before its second try is set to an hour, so the task
    /// stands still in it. The test waits a millisecond at a time until the notice is there, and reads it during that
    /// pause. The sentence names the name as typed, although `greet` has tried the one with `.local` too.
    /// `AppModel.cancelSignIn` then cancels the task, its pause ends, and nothing is left to try or to wait for.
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
    ///
    /// The first `/healthz` fails as when nothing can leave the phone, the second answers. A local name is behind it,
    /// so `attemptContact` tries again by itself after its pause, which the bench makes zero. The sign-in screen comes
    /// up, and the notice of the first failure is gone, because `reach` clears it.
    @Test func aFirstRequestThatFailsIsRetriedOnceByItself() async {
        bench.transport.on("GET", "/healthz", .failure(URLError(.notConnectedToInternet)), .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await model.connect(to: "mac.local").value
        #expect(model.route == .signIn && model.notice == nil && model.pendingContact == nil)
        #expect(bench.sent("GET", "/healthz").count == 2)
    }

    /// Two tries, one more when the app is active again, and from then on only the user's Retry.
    ///
    /// Every `/healthz` fails, and the test plays what follows step by step. `AppModel.connect` makes its two tries and
    /// keeps the address in `pendingContact`, with a notice that offers Settings and the test in Safari.
    /// `sceneBecameActive` stands for the moment iOS's question closes; it is called twice, and only the first call
    /// tries again. Then the script gets a good reply behind the failure, which still serves one more request: the
    /// first Retry fails, the second opens the sign-in screen.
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
    ///
    /// After the two tries of `AppModel.connect` the clock of the bench is moved past `PendingContact.lifetime`.
    /// `sceneBecameActive` then finds the contact too old and sends nothing; an address, unlike a code, is not dropped
    /// for it. The count stays at two requests, and Retry is still offered.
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
    ///
    /// `RelayAddress.isLocal` says no to an https name of Tailscale, a private network between one's own devices, so
    /// `attemptContact` makes a single try. The notice keeps Retry, and `Notice` adds the question about Tailscale
    /// because the name ends in its domain.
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
    ///
    /// `onSignInScreen` brings the phone to the form, and the script adds the reply of the login route. `isBusy` is
    /// true the moment `signInWithEmail` returns, before its task has sent anything. When the task is over
    /// `signedInAndPrepared` holds, and `watchRoute` proves that SwiftUI would have changed the screen. The request
    /// carries the tidied email and no `Authorization` header. The stored relay is what the next launch would read, and
    /// the one session request has brought the provider, `fake`, from the relay.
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
    ///
    /// `Bench.save` stores the relay as an older version of the app spelled it, with a capital letter, and without a
    /// token, as after a sign-out. The new model therefore starts on the sign-in screen of that relay, and
    /// `signInAppeared` asks what it offers. After the sign-in `finishSignIn` finds the saved relay through
    /// `relay(at:)`: one relay, the old id, and the token under the key of that id.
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
    ///
    /// The script queues four answers for the login route: a wrong password, a lock of ten minutes, a timeout, and the
    /// 502 that the Rust relay gives while the Python relay is down. Four attempts in a row each take the next one, and
    /// `SignInError.init` turns each into a case of its own. After the last the phone is still on the form, the buttons
    /// work again, and nothing was stored.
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
    ///
    /// Eight calls go through the inner `note`, each with one mistake: two at the login, four in the form for a new
    /// account, two in the reset. Each is stopped by a rule on the phone and ends in `refuse`, so `attemptSignIn` is
    /// never reached. The list of errors keeps their order, and the count of requests is still the two that
    /// `onSignInScreen` made.
    @Test func whatThePhoneCanSeeIsWrongCostsNoRequest() async {
        let model = await onSignInScreen()
        var errors: [SignInError?] = []
        /// Waits for an attempt and keeps the error it left under the form.
        ///
        /// The test hands it each task that the model returns. A refused field ends its task at once, and the error has
        /// been written before, so the wait is short. The order of the calls becomes the order of the list that the
        /// last check compares.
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
    ///
    /// The login reply waits five milliseconds, so the first attempt is still on its way when the second comes. Both
    /// calls are made in one go on the main actor, and the second finds `isBusy` set and gets a task that is over at
    /// once. One login reaches the relay, and the first attempt signs the phone in.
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
    ///
    /// The relay of `onSignInScreen` wants an invite code, and the script answers the sign-up with 201. Name and code
    /// are typed with spaces around them, and the body is compared whole, so a field too many would fail the test as
    /// well. The code keeps its small letters, because `normalize_code` in the Python relay reads it in capitals
    /// anyway. `signedInAndPrepared` shows that the new account is signed in at once, without a login of its own.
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

    /// A relay that takes everyone asks for no code, and the phone sends none.
    ///
    /// `Samples.authConfigOpen` is a relay with `SIGN_UP=open` and no Supabase project, so `SignInState.needsInvite` is
    /// false. A code of spaces is typed, and nothing is refused on the phone. The body has no `invite_code` at all,
    /// because `RelayClient.signUp` leaves out a code that is empty.
    @Test func aRelayOpenToEveryoneMakesAnAccountWithoutACode() async {
        let model = await onSignInScreen(config: Samples.authConfigOpen)
        #expect(model.signIn?.needsInvite == false && model.signIn?.offersOnline == false)
        bench.transport.on("POST", "/v1/auth/email/signup", .json(Samples.authResult, status: 201))
        await model.signUp(name: "Ada", email: "ada@example.com", password: "correct horse", inviteCode: " ").value
        model.pause()
        #expect(
            bench.sent("POST", "/v1/auth/email/signup").first?.jsonBody
                == ["name": "Ada", "email": "ada@example.com", "password": "correct horse"])
        #expect(signedInAndPrepared(model))
    }

    /// With a Supabase project the page is the way in for everyone, over plain http too: what is typed there goes to
    /// the project. The forms of the app are left to accounts of the relay itself, whose new ones need a code.
    ///
    /// The relay in `Samples.authConfigOnline` is open to everyone, and still `needsInvite` is true and an empty code
    /// is refused without a request. Then the test plays the web sheet: its closure keeps the address, reads
    /// `app_state` from the part behind the #, and answers as `backToApp` on the page would. The address opened is the
    /// relay's own, at http. `PageSignIn.reply` accepts the answer, the code goes once to the exchange route, and the
    /// phone is signed in.
    @Test func aRelayWithAProjectLeadsToItsPage() async throws {
        let model = await onSignInScreen(config: Samples.authConfigOnline)
        let state = try #require(model.signIn)
        #expect(state.offersOnline && state.needsInvite && state.offersEmail && state.missingProvidersNote == nil)
        #expect(
            state.httpWarning?.hasSuffix("Signing in with Google or Apple also keeps your password off this network.")
                == true)
        await model.signUp(name: "Ada", email: "ada@example.com", password: "correct horse", inviteCode: "").value
        #expect(model.signIn?.error == .missingInviteCode && bench.sent("POST", "/v1/auth/email/signup").isEmpty)

        bench.transport.on("POST", "/v1/auth/exchange", .json(Samples.authResult))
        let shown = Locked("")
        await model.signInOnPage { url, _ in
            shown.value = url.absoluteString
            let state = queryFields(of: "x?" + (url.fragment ?? ""))?["app_state"] ?? ""
            return URL(string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=\(state)")!
        }.value
        model.pause()
        #expect(shown.value.hasPrefix("http://mac.local:8000/#app_challenge="))
        #expect(bench.sent("POST", "/v1/auth/exchange").count == 1 && signedInAndPrepared(model))
    }

    /// The error carries the email, because the command on the Mac needs it.
    ///
    /// The script refuses the first reset with `code_invalid` and accepts the second. `resetPassword` has told
    /// `attemptSignIn` that this is a reset, so the refusal becomes the sentence with `app.account reset` and the email
    /// in it. With the second code the phone is signed in, and the last request holds exactly the three fields.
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
    ///
    /// `onSignInScreen` has brought an empty phone to the sign-in screen of a new relay. `AppModel.cancelSignIn`
    /// empties `signIn`, and `watchRoute` proves that SwiftUI would draw the screen again. No relay was saved, so the
    /// route leads back to the welcome screen.
    @Test func leavingTheSignInScreenGoesBackToWhereTheUserWas() async {
        let model = await onSignInScreen()
        let fired = watchRoute(model)
        model.cancelSignIn()
        #expect(fired.isSet && model.route == .welcome && model.signIn == nil)
    }

    /// Opened without a typed address: it asks until it knows what the relay offers, and not again after that.
    ///
    /// The relay is saved without a token, so the model starts on its sign-in screen and no first contact takes place.
    /// The script answers the question about the ways in with a timeout, then a 502, then the real answer.
    /// `signInAppeared` is called as the screen and its Retry would call it, and each answer leaves a state of its own:
    /// one reason, another reason, the form. The fourth call sends nothing because the answer is known, and `/healthz`
    /// is never asked.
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
    /// The tests of Apple queue several of these, each with its own nonce, and can tell afterwards which one an attempt
    /// has used. Ten minutes are what the relay gives a nonce as well.
    ///
    /// - Parameter nonce: `String`.
    /// - Returns: `FakeTransport.Reply`, good for ten minutes.
    private func challenge(_ nonce: String) -> FakeTransport.Reply {
        .json(#"{"nonce": "\#(nonce)", "expires_in": 600}"#)
    }

    /// The relay takes a nonce for ten minutes: a screen left open must not offer a dead one.
    ///
    /// The relay offers Apple and has three nonces queued. The first comes with `AppModel.connect`, through `reach`,
    /// and its hash is the example that the relay's own tests check too. Then the clock of the bench moves: at seven
    /// minutes `signInAppeared` keeps the nonce, at eight minutes and a second it fetches the next. `sceneBecameActive`
    /// fetches one whatever the age, and the last check shows that the request carries no token.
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
    ///
    /// The relay of `onSignInScreen` offers email and passkeys only. `signInAppeared` and `sceneBecameActive` both lead
    /// to `refreshChallenge`, which stops at `offersApple`, so the challenge route is never asked.
    @Test func aRelayWithoutAppleIsNotAskedForANonce() async {
        let model = await onSignInScreen()
        await model.signInAppeared().value
        await model.sceneBecameActive().value
        #expect(bench.sent("POST", "/v1/auth/challenge").isEmpty && model.signIn?.challenge == nil)
    }

    /// The first attempt wants an invite: the name Apple gave is kept for the second, the nonce is not.
    ///
    /// The script refuses the first sign-in with Apple with `invite_required`, accepts the second, and queues three
    /// nonces. The first attempt sends the token, the first nonce and the name, and afterwards the second nonce waits
    /// for the next try. The second attempt has no name from Apple, yet its body carries the one kept in
    /// `signIn.appleName`, with the second nonce and the code. At the end the relay's token is the only secret on the
    /// phone, and Apple's token is nowhere in the store.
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
    ///
    /// No route of the relay is scripted for Apple, because neither ending sends anything there. A closed sheet leaves
    /// no error and no notice, a failed one the sentence about a free Apple ID. After each call of `appleSignInFailed`
    /// the next nonce of the queue is there, and the old one is never used again.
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
    ///
    /// The fake transport plays Google's server as well, under the path `/token`, beside the relay's route for Google.
    /// The closure stands for the web sheet: it keeps the address and the scheme, and answers as Google would, with the
    /// `state` of the address. The checks follow the way: Google's page got the hash of the relay's nonce, the code was
    /// traded at `oauth2.googleapis.com`, and the relay got Google's ID token with the nonce itself and the invite
    /// code. `signedInAndPrepared` shows the relay's token as the only secret, and Google's tokens are neither in the
    /// stored settings nor among the relays.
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
    ///
    /// The closure throws `CancellationError`, as `SignInView.openWebSheet` does when the user closes the sheet.
    /// `attemptSignIn` takes it for a cancel: no error under the form, no notice, and the buttons work again. Only the
    /// nonce was fetched, before the sheet; neither Google's server nor the relay's route for Google was asked.
    @Test func closingTheGoogleSheetEndsTheAttemptWithoutAWord() async {
        let model = await onSignInScreen(config: Samples.authConfig)
        await model.signInWithGoogle { _, _ in throw CancellationError() }.value
        #expect(
            model.signIn?.error == nil && model.notice == nil && model.signIn?.isBusy == false && model.route == .signIn
        )
        #expect(bench.sent("POST", "/token").isEmpty && bench.sent("POST", "/v1/auth/google").isEmpty)
    }

    /// A foreign `state` is a failure the user hears about; Google's own "no" to this attempt is not.
    ///
    /// In the first attempt the sheet comes back with somebody else's `state` and a code. `GoogleSignIn.reply` refuses
    /// it before anything is sent, and the user reads that Google did not complete the sign-in. In the second the
    /// `state` is right but Google said no: the attempt ends without a message, and again no code goes to Google's
    /// server.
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

    // MARK: The relay's page

    /// The sign-in screen of a relay on https: passkeys are offered there only.
    ///
    /// The two tests of the relay's page begin with it. The address is an https one of Tailscale, because
    /// `SignInState.offersPasskey` needs https, and `onSignInScreen` does the rest with a relay that offers email and
    /// passkeys.
    ///
    /// - Returns: `AppModel`.
    private func onSecureSignInScreen() async -> AppModel {
        await onSignInScreen("https://mac.tail1234.ts.net")
    }

    /// The page has seen the challenge only; the verifier leaves the phone with the code, at the exchange.
    ///
    /// The closure plays the sheet and the page: it keeps the address, reads `app_state` from the part behind the #,
    /// and comes back with a code as `backToApp` would. The address is the relay's own at https, and the scheme the one
    /// of the app. The relay gets the code together with a verifier, and the test hashes that verifier with
    /// `SignInSupport.pkceChallenge`: the result is the challenge the page was given. `watchRoute` and
    /// `signedInAndPrepared` then show the phone signed in to the https relay.
    @Test func thePasskeyPageHandsBackACodeThatIsExchangedWithTheVerifier() async throws {
        let model = await onSecureSignInScreen()
        #expect(model.signIn?.offersPasskey == true)
        bench.transport.on("POST", "/v1/auth/exchange", .json(Samples.authResult))
        let shown = Locked<[String]>([])
        let fired = watchRoute(model)

        await model.signInOnPage { url, scheme in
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
    ///
    /// Three attempts follow each other on the same screen. A foreign `state` is caught by `PageSignIn.reply`, and the
    /// exchange route is never asked. A closed sheet ends without an error, and the buttons work again. In the third
    /// the relay refuses a well-formed code with `code_invalid`, which outside a reset becomes the sentence that the
    /// sign-in took too long, and nothing is stored.
    @Test func aCodeFromAnotherAttemptIsNotExchangedAndAClosedSheetSaysNothing() async {
        let model = await onSecureSignInScreen()
        await model.signInOnPage { _, _ in
            URL(
                string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=someone-elses-state-000"
            )!
        }.value
        #expect(model.signIn?.error == .pageFailed && bench.sent("POST", "/v1/auth/exchange").isEmpty)

        await model.signInOnPage { _, _ in throw CancellationError() }.value
        #expect(model.signIn?.error == nil && model.notice == nil && model.signIn?.isBusy == false)

        bench.transport.on(
            "POST", "/v1/auth/exchange", .status(403, detail: "This code is not valid.", code: "code_invalid"))
        await model.signInOnPage { url, _ in
            let state = queryFields(of: "x?" + (url.fragment ?? ""))?["app_state"] ?? ""
            return URL(string: "askrelay://auth?code=o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI&state=\(state)")!
        }.value
        #expect(model.signIn?.error == .pageCodeInvalid && model.route == .signIn && bench.secrets.all.isEmpty)
    }
}
