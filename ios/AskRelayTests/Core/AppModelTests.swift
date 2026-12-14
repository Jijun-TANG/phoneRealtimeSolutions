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
    @Test func aFirstLaunchShowsTheWelcomeScreen() {
        let model = bench.model()
        #expect(model.route == .welcome && model.signIn == nil && model.tokens.isEmpty)
    }

    /// Exactly what the first version of the app stored, under its keys.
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
    @Test func theRelayRoleShowsRelayModeAndIsRemembered() {
        let model = bench.model()
        let fired = watchRoute(model)
        model.role = .relay
        #expect(fired.isSet && model.route == .relayMode)
        #expect(bench.model().route == .relayMode)
    }

    /// The relay is already named on that screen: no address to type again.
    @Test func aSavedRelayWithoutATokenShowsItsSignInScreen() {
        let relay = bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: nil)
        let model = bench.model()
        #expect(model.route == .signIn && model.signIn?.relayURL == relay.baseURL && model.signIn?.name == "Studio")
    }

    /// The only writer of a token: the Keychain and the screen can never say two different things.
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
    @Test func removingTheLastRelayGoesBackToTheWelcomeScreen() {
        let (model, relay) = bench.signedIn()
        let fired = watchRoute(model)
        model.remove(relay)
        #expect(fired.isSet && model.route == .welcome)
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty && StoredState.relays(in: bench.defaults).isEmpty)
    }

    /// Asks, session and token belong to one relay: the next one gets none of them.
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
