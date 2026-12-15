//  AppModelTests.swift — the root route, the tokens behind it, the saved relays, and the rule for
//  a token the relay refuses.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What every screen stands on: the route, the tokens, the saved relays, and a refused token.
@MainActor
struct AppModelTests {
    let bench = Bench()

    // MARK: Route

    /// Nothing is stored: no relay, so nothing to sign in to either.
    ///
    /// A new bench is an empty phone, and `AppModel.init` finds neither a relay nor a token on it. `AppModel.route` is
    /// what `RootView` reads to choose the screen, and without a relay that is `WelcomeView`. Nobody is asked for this:
    /// the start of the model makes no request.
    @Test func aFirstLaunchShowsTheWelcomeScreen() {
        let model = bench.model()
        #expect(model.route == .welcome && model.signIn == nil && model.tokens.isEmpty)
    }

    /// Exactly what the first version of the app stored, under its keys.
    ///
    /// The values are written by hand and not with `Bench.save`, which uses the functions of today: a key or a form
    /// that has changed would otherwise pass unnoticed. `AppModel.init` then reads them through `StoredState`. The
    /// relay, its token and the tabs must be there without the user doing anything.
    @Test func aPhonePairedBeforeTheUpdateIsStillPaired() {
        let relay = RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac)
        bench.defaults.set("scanner", forKey: "role")
        bench.defaults.set(try? JSONEncoder().encode([relay]), forKey: "relays")
        bench.defaults.set(relay.id.uuidString, forKey: "activeRelay")
        bench.secrets.set("old-token", for: "relay-token.\(relay.id.uuidString)")

        let model = bench.model()
        #expect(model.route == .tabs && model.tokens == [relay.id: "old-token"] && model.activeRelay == relay)
    }

    /// The second model is the next launch: an iPad on a table comes back as a relay.
    ///
    /// Setting `AppModel.role` is all that the button "Use this device as a relay" does. The property stores itself in
    /// the defaults whenever it changes, and `AppModel.route` looks at it before it looks at relays and sign-ins.
    /// `watchRoute` proves that the screen would follow at once.
    @Test func theRelayRoleShowsRelayModeAndIsRemembered() {
        let model = bench.model()
        let fired = watchRoute(model)
        model.role = .relay
        #expect(fired.isSet && model.route == .relayMode)
        #expect(bench.model().route == .relayMode)
    }

    /// The relay is already named on that screen: no address to type again.
    ///
    /// `Bench.save` stores the relay and leaves the token out, as it is after a sign-out. The last thing
    /// `AppModel.init` does is to call `showSignInIfSignedOut`, which fills `AppModel.signIn` with the name and the
    /// address of that relay. What the relay offers is not asked yet: `signInAppeared` does that when the screen comes
    /// up.
    @Test func aSavedRelayWithoutATokenShowsItsSignInScreen() {
        let relay = bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: nil)
        let model = bench.model()
        #expect(model.route == .signIn && model.signIn?.relayURL == relay.baseURL && model.signIn?.name == "Studio")
    }

    /// The only writer of a token: the Keychain and the screen can never say two different things.
    ///
    /// The sign-in is taken away first, so that the route depends on the token alone. Then the test calls
    /// `AppModel.setToken` as `finishSignIn` and `endSignIn` do, once with a token and once with none. Each time it
    /// compares the secret store, the route and the box of `watchRoute`, which has to be made anew because it reports
    /// one change only.
    @Test func setTokenIsWhatMovesTheRouteAndTheSecretStoreTogether() {
        let relay = bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: nil)
        let model = bench.model()
        model.signIn = nil
        #expect(model.route == .signIn)  // no token: still the sign-in screen

        var fired = watchRoute(model)
        model.setToken("tok-9", for: relay.id)
        #expect(fired.isSet && model.route == .tabs)
        #expect(bench.secrets.all == ["relay-token.\(relay.id.uuidString)": "tok-9"])

        fired = watchRoute(model)
        model.setToken(nil, for: relay.id)
        #expect(fired.isSet && model.route == .signIn && bench.secrets.all.isEmpty)
    }

    // MARK: Relays

    /// Its token goes with it, and so does its row in UserDefaults.
    ///
    /// `AppModel.remove` belongs to the button Remove in the list of relays, and `deleteAccount` calls it once the
    /// relay has deleted the account. With no relay left there is none to sign in to, so the welcome screen follows and
    /// not the sign-in screen. The stored list is read back through `StoredState`, as the next start would read it.
    @Test func removingTheLastRelayGoesBackToTheWelcomeScreen() {
        let (model, relay) = bench.signedIn()
        let fired = watchRoute(model)
        model.remove(relay)
        #expect(fired.isSet && model.route == .welcome)
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty && StoredState.relays(in: bench.defaults).isEmpty)
    }

    /// Asks, session and token belong to one relay: the next one gets none of them.
    ///
    /// An ask is made on the first relay, only to have a session and a card that can be lost. `AppModel.select` clears
    /// them and calls `prepare`, whose requests must now go to the address of the iPad with the token of the iPad. Then
    /// the first relay loses its token, and selecting it again leads to its sign-in screen instead of the tabs.
    @Test func selectingAnotherRelayStartsOverThere() async {
        let (model, first) = bench.signedIn()
        let second = RelayProfile(name: "iPad", kind: "ipad", baseURL: URL(string: "http://192.168.1.20:8000")!)
        model.relays.append(second)
        model.setToken("tok-ipad", for: second.id)
        await model.ask(jpegs: [Data("page".utf8)], tapped: .now).value
        #expect(model.asks.count == 1)

        await model.select(second).value
        #expect(model.activeRelay == second && model.asks.isEmpty && model.route == .tabs)
        #expect(StoredState.activeRelayID(in: bench.defaults) == second.id)
        let health = bench.sent("GET", "/healthz").last
        #expect(health?.url?.host == "192.168.1.20")
        #expect(bench.bearer(bench.sent("POST", "/v1/sessions").last) == "Bearer tok-ipad")

        // A relay that has no token: selecting it shows its sign-in screen.
        model.setToken(nil, for: first.id)
        let fired = watchRoute(model)
        model.select(first)
        #expect(fired.isSet && model.route == .signIn && model.signIn?.relayURL == first.baseURL)
        model.pause()
    }

    /// The token travels in the fragment, which no server sees. No page on a device in Relay mode, no link without a token.
    ///
    /// `SettingsView` and `AccountView` show the link to the page only when `AppModel.practicePageURL` gives an
    /// address. The test changes the kind of the relay in place and then removes the token, and each time there must be
    /// none. On the Mac the page is served by the Python relay, and its script takes the token out of the address as
    /// soon as it has read it.
    @Test func thePracticePageOpensWithTheTokenAndOnlyOnAMac() {
        let (model, relay) = bench.signedIn()
        #expect(model.practicePageURL?.absoluteString == "http://mac.local:8000/#t=tok-1")
        for kind in ["ipad", "iphone"] {
            model.relays[0].kind = kind
            #expect(model.practicePageURL == nil)
        }
        model.relays[0].kind = "mac"
        model.setToken(nil, for: relay.id)
        #expect(model.practicePageURL == nil)
    }

    /// Read back by a second model, as at the next launch.
    ///
    /// The first model changes its settings as the screens do, two of them directly and the instruction through
    /// `AppModel.setInstruction`. `AppModel.settings` stores itself at every change, so there is nothing to save at the
    /// end. The second model gets the same defaults from the bench and must start with the same values.
    @Test func settingsAreKept() {
        let model = bench.model()
        #expect(model.settings.confirmBeforeSending)
        model.settings.confirmBeforeSending = false
        model.settings.explanationLanguage = .french
        model.setInstruction("  Short answers.  ")
        let again = bench.model()
        #expect(!again.settings.confirmBeforeSending && again.settings.explanationLanguage == .french)
        #expect(again.settings.instruction == "Short answers.")
    }

    // MARK: A refused token

    /// A call was refused, and `/v1/me` refuses the same token or does not exist: the phone signs out.
    ///
    /// It runs once for each answer in the list. `AppModel.reloadHistory` stands here for any call with a token:
    /// `authorized` makes it, gets the 401, and has `confirmToken` ask `/v1/me` with the same token. When that route
    /// says no as well, `endSignIn` removes the token and brings up the sign-in screen of that relay, and the banner
    /// gives the reason. The refused call is not made again.
    ///
    /// - Parameter status: `Int`, what `/v1/me` answers; 404 and 405 come from a relay without accounts.
    @Test(arguments: [401, 404, 405])
    func a401IsFinalWhenTheAccountRouteAgrees(status: Int) async {
        let (model, relay) = bench.signedIn()
        bench.transport.on("GET", "/v1/sessions", .status(401, detail: "missing or invalid token"))
        bench.transport.on(
            "GET", "/v1/me", .status(status, detail: status == 401 ? "missing or invalid token" : "Not Found"))
        let fired = watchRoute(model)

        await model.reloadHistory().value
        #expect(fired.isSet && model.route == .signIn)
        #expect(model.tokens.isEmpty && bench.secrets.all.isEmpty)
        #expect(model.notice == .signedOut(relay: "Studio"))
        // The relay stays, for signing in again.
        #expect(model.relays == [relay] && model.signIn?.relayURL == relay.baseURL)
        #expect(bench.sent("GET", "/v1/sessions").count == 1)
        #expect(bench.bearer(bench.sent("GET", "/v1/me").first) == "Bearer tok-1")
    }

    /// `/v1/me` takes the token, so the refusal was out of date: the second try works and the user sees nothing.
    ///
    /// The list of sessions is scripted to be refused once and then to arrive. In between `AppModel.confirmToken` asks
    /// `/v1/me` and waits a moment, a second on a phone, so that the relay can catch up. `AppModel.authorized` then
    /// makes the same call again, and `reloadHistory` gets the list as if nothing had happened.
    @Test func a401FromARelayThatIsCatchingUpIsSentOnceMore() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "GET", "/v1/sessions", .status(401, detail: "missing or invalid token"), .json(Samples.sessionsList))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))

        await model.reloadHistory().value
        #expect(model.route == .tabs && model.tokens.count == 1 && model.notice == nil)
        #expect(model.history.sessions.count == 1 && bench.sent("GET", "/v1/sessions").count == 2)
    }

    /// One check and one more try, not a loop.
    ///
    /// The route refuses every time, and `/v1/me` says that the token is good. After its second call
    /// `AppModel.authorized` gives up and throws `AlreadyNoticed`, by which `reloadHistory` knows that the banner has
    /// the words already. The counts at the end are the proof against a loop: two calls and one check.
    @Test func a401TwiceWithAGoodTokenKeepsTheTokenAndSaysSo() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/sessions", .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", .json(Samples.account))

        await model.reloadHistory().value
        #expect(model.route == .tabs && bench.secrets.all.count == 1)
        #expect(model.notice == .stillRefused)
        #expect(bench.sent("GET", "/v1/sessions").count == 2 && bench.sent("GET", "/v1/me").count == 1)
    }

    /// Doubt never signs a phone out.
    ///
    /// Only a 401, 404 or 405 answer to `GET /v1/me` removes a token: the front door's 502 while the Python relay
    /// is down, a 5xx, a 429, a body that is not JSON and no answer at all do not.
    ///
    /// It runs once for each reply in the list. `AppModel.reloadHistory` is refused with a 401, and the question to
    /// `/v1/me` that follows gets an answer that says nothing about the token. So `AppModel.verdict` is "unknown",
    /// `confirmToken` only puts a notice on the banner, and the refused call is not made again.
    ///
    /// - Parameter reply: `FakeTransport.Reply`, what `/v1/me` answers.
    @Test(arguments: [
        FakeTransport.Reply.status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"),
        .data(Data("Internal Server Error".utf8), status: 500),
        .status(429, detail: "slow down", code: "busy", retryAfter: 2),
        .data(Data("<html>hello</html>".utf8)),
        .failure(URLError(.networkConnectionLost)),
    ])
    func anythingElseFromTheAccountRouteKeepsTheToken(reply: FakeTransport.Reply) async {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/sessions", .status(401, detail: "missing or invalid token"))
        bench.transport.on("GET", "/v1/me", reply)

        await model.reloadHistory().value
        #expect(model.route == .tabs && model.tokens.count == 1 && bench.secrets.all.count == 1)
        #expect(model.notice == .signInUnconfirmed)
        #expect(bench.sent("GET", "/v1/sessions").count == 1)  // no retry: nothing is known
    }

    /// Both forms of a cancel, in history, search, account and ask: none of them is a failure.
    ///
    /// `AppModel.prepare` first brings the relay online, so that a wrong change of the status would show. Then four
    /// different calls run one after the other, and the fake transport answers each of them with a cancel. Each call
    /// asks `isCancellation` before it treats anything as an error, and so it ends without a word. The ask also makes
    /// room for the next question, and its card stays as it was.
    @Test func aCancelledRequestChangesNoNoticeAndNoStatus() async {
        let (model, _) = bench.signedIn()
        await model.prepare()
        model.pause()
        let status = model.status
        bench.transport.on("GET", "/v1/sessions", .failure(URLError(.cancelled)))
        bench.transport.on("GET", "/v1/search", .failure(CancellationError()))
        bench.transport.on("GET", "/v1/me", .failure(URLError(.cancelled)))
        bench.transport.on("POST", Bench.asksPath, .failure(URLError(.cancelled)))

        await model.reloadHistory().value
        await model.search("canberra").value
        await model.refreshAccount().value
        await model.ask(jpegs: [Data("page".utf8)], tapped: .now).value
        #expect(model.notice == nil && model.status == status && model.status.isOnline)
        #expect(model.history.failure == nil && model.history.searchFailure == nil)
        #expect(model.asks.first?.phase == .waiting && model.asking == nil)
    }
}
