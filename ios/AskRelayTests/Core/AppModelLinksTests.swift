//  AppModelLinksTests.swift — the links that open the app: a pairing QR code, an invite, a
//  password reset, the one-time code of "Connect an iPhone".

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What an askrelay:// link does to the app, and what it may not do without asking.
@MainActor
struct AppModelLinksTests {
    let bench = Bench()

    static let relayField = "url=http%3A%2F%2Fmac.local%3A8000"
    static let pairToken = "0123456789abcdef0123456789abcdef.0123456789abcdef"
    static let pair = URL(string: "askrelay://pair?\(relayField)&token=\(pairToken)&name=Studio&kind=mac")!
    static let code = "ir3Lzl4b4s-tlMirvq_-Ra6WP-qEoM-ve0f87gmcKl8"
    static let appCode = URL(string: "askrelay://account?\(relayField)&code=\(code)")!

    /// A relay that is up and answers the code exchange.
    ///
    /// - Parameter replies: `FakeTransport.Reply...`, one per exchange; the last one stays.
    private func relayExchanges(_ replies: FakeTransport.Reply...) {
        for reply in replies { bench.transport.on("POST", "/v1/auth/exchange", reply) }
        bench.relayIsUp()
    }

    /// Opens a link to a relay this phone does not know and says yes to the question.
    ///
    /// - Parameters:
    ///   - link: `URL`.
    ///   - model: `AppModel`.
    private func open(_ link: URL, in model: AppModel) async {
        model.handle(link: link)
        await model.confirmPendingLink().value
    }

    // MARK: Pairing

    /// Anyone can make such a link: before the yes nothing is stored and nothing is sent.
    @Test func aLinkToAnUnknownRelayWaitsForTheUsersYes() async {
        bench.relayIsUp()
        let model = bench.model()
        await model.handle(link: Self.pair).value
        #expect(model.pendingLink?.host == "mac.local")
        #expect(model.pendingLink?.question == "Connect to mac.local? Only continue if this is your own relay.")
        #expect(
            model.route == .welcome && model.relays.isEmpty && bench.secrets.all.isEmpty
                && bench.transport.requests.isEmpty)

        model.dismissPendingLink()
        #expect(model.pendingLink == nil && model.relays.isEmpty && bench.secrets.all.isEmpty)

        model.handle(link: Self.pair)
        let fired = watchRoute(model)
        await model.confirmPendingLink().value
        model.pause()
        #expect(fired.isSet && model.route == .tabs && model.pendingLink == nil)
        #expect(model.relays.map(\.name) == ["Studio"] && model.activeRelay?.baseURL == Bench.mac)
        #expect(bench.secrets.all.values.map { $0 } == [Self.pairToken])
        #expect(bench.bearer(bench.sent("POST", "/v1/sessions").first) == "Bearer \(Self.pairToken)")
    }

    /// No question for an address the phone already has, in whatever case; the new name and token replace the old.
    @Test func aPairingLinkForAKnownRelayPairsAtOnceAndUpdatesIt() async {
        let (model, relay) = bench.signedIn()
        model.role = .relay
        let again = URL(
            string: "askrelay://pair?url=http%3A%2F%2FMAC.local%3A8000&token=\(Self.pairToken)&name=Bureau&kind=mac")!
        await model.handle(link: again).value
        model.pause()
        #expect(model.pendingLink == nil && model.relays.count == 1 && model.relays.first?.id == relay.id)
        #expect(
            model.relays.first?.name == "Bureau" && model.tokens[relay.id] == Self.pairToken && model.route == .tabs)
    }

    /// The links of the web sign-in sheet get no notice here, not even a broken one.
    @Test func aBrokenLinkIsSaidSoAndTheSheetsOwnLinksAreIgnored() async {
        let model = bench.model()
        model.handle(link: URL(string: "askrelay://pair?url=ftp%3A%2F%2Fmac.local&token=short")!)
        #expect(model.notice == .invalidLink && model.pendingLink == nil)
        model.dismissNotice()

        // askrelay://auth?… answers the web sign-in sheet, which gets it itself.
        model.handle(link: URL(string: "askrelay://auth?code=\(Self.code)&state=0123456789abcdef0123")!)
        model.handle(link: URL(string: "askrelay://auth?done=1")!)
        model.handle(link: URL(string: "askrelay://auth?nonsense")!)
        #expect(
            model.notice == nil && model.pendingLink == nil && model.route == .welcome
                && bench.transport.requests.isEmpty)
    }

    // MARK: Invite and reset

    /// The link `app.account invite` prints.
    @Test func anInviteLinkOpensCreateAccountWithTheCodeFilledIn() async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await open(URL(string: "askrelay://account?\(Self.relayField)&invite=ABCDE-12345")!, in: model)
        #expect(
            model.route == .signIn && model.signIn?.mode == .createAccount && model.signIn?.inviteCode == "ABCDE-12345")
        #expect(model.signIn?.relayURL == Bench.mac)
        // The code lives in memory only.
        #expect(bench.secrets.all.isEmpty && !"\(bench.defaults.dictionaryRepresentation())".contains("ABCDE-12345"))
    }

    /// The link `app.account reset` prints; the email comes out as the relay stores it.
    @Test func aResetLinkOpensTheResetFormForThatEmail() async {
        bench.transport.on("GET", "/healthz", .json(Bench.health))
        bench.transport.on("GET", "/v1/auth/config", .json(Samples.authConfigEmailOnly))
        let model = bench.model()
        await open(
            URL(string: "askrelay://account?\(Self.relayField)&reset=FGHJK-67890&email=Ada%40Example.com")!, in: model)
        #expect(
            model.signIn?.mode == .resetPassword && model.signIn?.resetCode == "FGHJK-67890"
                && model.signIn?.email == "ada@example.com")
    }

    // MARK: The one-time code of a QR

    /// The code is all the phone sends: no token yet, and no name to type.
    @Test func theCodeOfAQRSignsThePhoneIn() async {
        relayExchanges(.json(Samples.authResult))
        let model = bench.model()
        model.handle(link: Self.appCode)
        #expect(model.pendingLink != nil && bench.transport.requests.isEmpty)  // nothing is sent before the yes
        let fired = watchRoute(model)
        await model.confirmPendingLink().value
        model.pause()

        let exchange = bench.sent("POST", "/v1/auth/exchange")
        #expect(
            exchange.count == 1 && exchange.first?.jsonBody == ["code": Self.code]
                && bench.bearer(exchange.first) == nil)
        #expect(
            fired.isSet && model.route == .tabs && model.account?.name == "Ada Lovelace" && model.pendingContact == nil)
        #expect(model.relays.first?.name == "Studio" && model.relays.first?.kind == "mac")  // from /healthz
        #expect(bench.secrets.all.values.map { $0 } == [Samples.token])
    }

    /// The first request to a local address can be failed by iOS's local-network alert: the code must survive it.
    @Test func aFirstRequestThatFailsSendsTheSameCodeAgain() async {
        relayExchanges(.failure(URLError(.notConnectedToInternet)), .json(Samples.authResult))
        let model = bench.model()
        await open(Self.appCode, in: model)
        model.pause()
        #expect(bench.sent("POST", "/v1/auth/exchange").map { $0.jsonBody?["code"] } == [Self.code, Self.code])
        #expect(model.route == .tabs && model.notice == nil)
    }

    /// A code nobody has looked at is still good: it is kept for the return to the app, and for Retry.
    @Test func aRelayThatNeverAnswersKeepsTheCodeForRetry() async {
        relayExchanges(.failure(URLError(.notConnectedToInternet)))
        let model = bench.model()
        await open(Self.appCode, in: model)
        #expect(model.notice == .unreachable(relay: Bench.mac, reason: .noRoute) && model.route == .welcome)
        #expect(model.pendingContact?.purpose == .appCode(Self.code) && model.canRetryContact)
        #expect(bench.sent("POST", "/v1/auth/exchange").count == 2)

        bench.transport.on("POST", "/v1/auth/exchange", .json(Samples.authResult))
        await model.sceneBecameActive().value  // the alert closed: the failure still queued
        await model.retryContact().value
        model.pause()
        #expect(model.route == .tabs && !model.canRetryContact)
        #expect(bench.sent("POST", "/v1/auth/exchange").allSatisfy { $0.jsonBody?["code"] == Self.code })
    }

    /// The relay has looked at it: sending it again could only be refused again.
    @Test func aCodeTheRelayRefusedIsDropped() async {
        relayExchanges(.status(403, detail: "This code is not valid.", code: "code_invalid"), .json(Samples.authResult))
        let model = bench.model()
        await open(Self.appCode, in: model)
        #expect(
            model.notice == .codeExpired && model.pendingContact == nil && !model.canRetryContact
                && model.route == .welcome)
        await model.retryContact().value
        await model.sceneBecameActive().value
        #expect(bench.sent("POST", "/v1/auth/exchange").count == 1)  // a spent code is never sent again
    }

    /// A 502 says nothing about the code: the Python relay has not seen it.
    @Test func theFrontDoorAnsweringForTheAccountServiceDoesNotCostTheCode() async {
        relayExchanges(
            .status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"), .json(Samples.authResult)
        )
        let model = bench.model()
        await open(Self.appCode, in: model)
        #expect(model.notice == .accountServiceDown && model.canRetryContact)
        await model.retryContact().value
        model.pause()
        #expect(model.route == .tabs)
    }

    /// The relay keeps a code for two minutes, so the phone does too, the time of the question included.
    @Test func aCodeIsDroppedTwoMinutesAfterItsLinkWasOpened() async {
        relayExchanges(.failure(URLError(.notConnectedToInternet)))
        let model = bench.model()
        model.handle(link: Self.appCode)
        bench.advance(seconds: 119)  // the question stayed on screen: the clock ran
        await model.confirmPendingLink().value
        #expect(bench.sent("POST", "/v1/auth/exchange").count == 2 && model.canRetryContact)

        bench.advance(seconds: 2)
        await model.retryContact().value
        #expect(model.notice == .codeExpired && model.pendingContact == nil)
        #expect(bench.sent("POST", "/v1/auth/exchange").count == 2)
    }
}
