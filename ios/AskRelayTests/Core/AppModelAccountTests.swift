//  AppModelAccountTests.swift — the signed-in account: its name, its password, signing out here
//  and everywhere, deleting it.

import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import AskRelay

@MainActor
struct AppModelAccountTests {
    let bench = Bench()

    @Test func theAccountIsFetchedWithTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/me", .json(Samples.mePasskeys))
        await model.refreshAccount().value
        #expect(model.account?.email == "u58b1c1fb59234e@example.org" && model.account?.passkeys.count == 1 && model.account?.hasPassword == true)
        #expect(bench.bearer(bench.sent("GET", "/v1/me").first) == "Bearer tok-1")
    }

    /// The iPad relay and an older Mac relay have no `/v1/me`: no account to show, and the pairing
    /// token stays.
    @Test(arguments: [404, 405])
    func aRelayWithoutAccountsHasNoAccountAndKeepsItsToken(status: Int) async {
        let (model, _) = bench.signedIn(kind: "ipad")
        bench.transport.on("GET", "/v1/me", .status(status, detail: "this relay has no such route"))
        await model.refreshAccount().value
        #expect(model.account == nil && model.notice == nil && model.route == .tabs && bench.secrets.all.count == 1)
    }

    @Test func renamingSendsTheNewNameAndShowsWhatTheRelayKept() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("PATCH", "/v1/me", .json(Samples.account))
        await model.rename(to: "  Ada  ").value
        #expect(bench.sent("PATCH", "/v1/me").first?.jsonBody == ["name": "Ada"] && model.account?.name == "Ada Lovelace")

        await model.rename(to: " ").value
        #expect(model.notice == .refused(.invalidName) && bench.sent("PATCH", "/v1/me").count == 1)
    }

    @Test func aNewPasswordComesWithANewTokenWhichIsKept() async {
        let (model, relay) = bench.signedIn()
        bench.transport.on("POST", "/v1/me/password",
                           .status(403, detail: "Wrong password.", code: "wrong_password"), .json(Samples.authResult))
        await model.changePassword(current: "a guess", new: "a new password").value
        #expect(model.notice == .refused(.wrongPassword) && model.tokens[relay.id] == "tok-1")

        let fired = watchRoute(model)
        await model.changePassword(current: "the old one", new: "a new password").value
        #expect(model.notice == nil && model.route == .tabs && fired.isSet)  // `tokens` changed: the route was read again
        #expect(model.tokens[relay.id] == Samples.token && bench.secrets.all == [StoredState.tokenKey(for: relay.id): Samples.token])
        let request = bench.sent("POST", "/v1/me/password").last
        #expect(request?.jsonBody == ["current_password": "the old one", "new_password": "a new password"])
        #expect(bench.bearer(request) == "Bearer tok-1")

        await model.changePassword(current: "the old one", new: "short").value
        #expect(model.notice == .refused(.weakPassword) && bench.sent("POST", "/v1/me/password").count == 2)
    }

    @Test func signingOutForgetsTheTokenAndKeepsTheRelay() async {
        let (model, relay) = bench.signedIn()
        await model.prepare()
        bench.transport.on("GET", "/v1/me", .json(Samples.account))
        await model.refreshAccount().value
        let fired = watchRoute(model)

        model.signOut()
        #expect(fired.isSet && model.route == .signIn && model.signIn?.relayURL == relay.baseURL)
        #expect(model.tokens.isEmpty && bench.secrets.all.isEmpty && model.account == nil && model.asks.isEmpty)
        #expect(model.relays == [relay] && bench.model().route == .signIn)
    }

    @Test func signingOutEverywhereRotatesThenForgetsTheTokenHereToo() async {
        let (model, relay) = bench.signedIn()
        bench.transport.on("POST", "/v1/me/tokens/rotate", .failure(URLError(.timedOut)), .json(Samples.authResult))
        await model.signOutEverywhere().value
        #expect(model.notice == .offline && model.route == .tabs && model.tokens[relay.id] == "tok-1")  // nothing happened: still signed in

        let fired = watchRoute(model)
        await model.signOutEverywhere().value
        #expect(fired.isSet && model.route == .signIn && model.relays == [relay])
        #expect(model.tokens.isEmpty && bench.secrets.all.isEmpty)  // the new token the relay answered with is not kept
        #expect(bench.sent("POST", "/v1/me/tokens/rotate").allSatisfy { bench.bearer($0) == "Bearer tok-1" })
    }

    @Test func deletingTheAccountRemovesTheRelayAndItsToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("POST", "/v1/me/delete", .status(403, detail: "Wrong password.", code: "wrong_password"), .status(204))
        await model.deleteAccount(currentPassword: "a guess").value
        #expect(model.notice == .refused(.wrongPassword) && model.route == .tabs && model.relays.count == 1)

        let fired = watchRoute(model)
        await model.deleteAccount(currentPassword: "the right one").value
        #expect(fired.isSet && model.route == .welcome && model.relays.isEmpty && bench.secrets.all.isEmpty && model.account == nil)
        #expect(bench.sent("POST", "/v1/me/delete").last?.jsonBody == ["current_password": "the right one"])
        #expect(StoredState.relays(in: bench.defaults).isEmpty)
    }

    @Test func anAccountServiceThatIsDownIsNamed() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("PATCH", "/v1/me", .status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"))
        await model.rename(to: "Ada").value
        #expect(model.notice == .accountServiceDown && model.route == .tabs)
    }
}
