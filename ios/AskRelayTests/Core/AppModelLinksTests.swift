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
    /// The tests of the one-time code call this before they make a model, each with the replies its story needs.
    /// `POST /v1/auth/exchange` is the route that turns the code into a token. `Bench.relayIsUp` adds the rest:
    /// `/healthz`, from which the relay gets its name, and the session that is opened once the phone is signed in.
    ///
    /// - Parameter replies: `FakeTransport.Reply...`, one per exchange; the last one stays.
    private func relayExchanges(_ replies: FakeTransport.Reply...) {
        for reply in replies { bench.transport.on("POST", "/v1/auth/exchange", reply) }
        bench.relayIsUp()
    }

    /// Opens a link to a relay this phone does not know and says yes to the question.
    ///
    /// `AppModel.handle` is what `RootView` calls when iOS opens the app with a link; it keeps the link in
    /// `pendingLink` and waits. `confirmPendingLink` is the button Continue of the question. When this returns, the
    /// first contact with the relay is over, whether it went well or not.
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
    ///
    /// The same pairing link is opened twice on a phone without a relay. After `AppModel.handle` there is only the
    /// question, with the host in it: no relay, no token, not one request. The first time the user says no, and the
    /// link is forgotten. The second time `AppModel.confirmPendingLink` saves the relay with the token of the link and
    /// selects it, and `prepare` opens a session with that token.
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

    /// No question for an address the phone already has, in whatever case, as long as the user stays the same: the new
    /// name and token replace the old.
    ///
    /// The phone is signed in already, with an older token of the same user as the link, and set to Relay mode to make
    /// it harder. `AppModel.handle` finds the relay with `RelayAddress.same`, and `AppModel.changesAccount` sees the
    /// same user, so the link is opened without a question. The relay keeps its id while its name and its token change.
    /// Every such link also makes the phone a scanner again, which is why the tabs are on screen at the end.
    @Test func aPairingLinkForAKnownRelayPairsAtOnceAndUpdatesIt() async {
        let relay = bench.save(
            RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: "0123456789abcdef0123456789abcdef.old"
        )
        bench.relayIsUp()
        let model = bench.model()
        model.role = .relay
        let again = URL(
            string: "askrelay://pair?url=http%3A%2F%2FMAC.local%3A8000&token=\(Self.pairToken)&name=Bureau&kind=mac")!
        await model.handle(link: again).value
        model.pause()
        #expect(model.pendingLink == nil && model.relays.count == 1 && model.relays.first?.id == relay.id)
        #expect(
            model.relays.first?.name == "Bureau" && model.tokens[relay.id] == Self.pairToken && model.route == .tabs)
    }

    /// Anyone can make an account on an open relay, and its own pairing link or QR code: such a link must not move this
    /// phone into it without a word. Its next photos would go to the stranger.
    ///
    /// `Bench.signedIn` gives a phone that is signed in at the scripted relay. A pairing link of another user and the
    /// code of a QR link are handed to `AppModel.handle` in turn: each waits in `pendingLink` under the title Another
    /// account, and `AppModel.dismissPendingLink` forgets it. By then the token is unchanged and no
    /// `POST /v1/auth/exchange` has reached the relay. Only after `AppModel.confirmPendingLink` does the pairing link
    /// replace the token, and the relay is still saved once.
    @Test func aLinkToAnotherAccountOfAKnownRelayWaitsForTheUsersYes() async {
        let (model, relay) = bench.signedIn()
        for link in [Self.pair, Self.appCode] {
            await model.handle(link: link).value
            #expect(model.pendingLink?.title == "Another account" && model.tokens[relay.id] == "tok-1")
            #expect(
                model.pendingLink?.question.hasPrefix("This link signs this iPhone in to mac.local as another account")
                    == true)
            model.dismissPendingLink()
        }
        #expect(model.tokens[relay.id] == "tok-1" && bench.sent("POST", "/v1/auth/exchange").isEmpty)
        model.handle(link: Self.pair)
        await model.confirmPendingLink().value
        model.pause()
        #expect(model.tokens[relay.id] == Self.pairToken && model.relays.count == 1)
    }

    /// The links of the web sign-in sheet get no notice here, not even a broken one.
    ///
    /// `RelayLink` reads a link before anything else happens, and gives nil for one that is not all right.
    /// `AppModel.handle` then says so on the banner. A link that begins with `askrelay://auth` is different: it belongs
    /// to the sheet in which the user signs in on a web page, and the system hands it to that sheet. Should one come
    /// here as well, the model stays silent.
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
    ///
    /// The scripted relay says who it is and what it offers, which is all that is asked before the sign-in screen.
    /// After the yes `AppModel.contact` reaches it, and the sign-in screen comes up on Create account with the code in
    /// its field. Whoever has the code can make an account, so the test searches the secrets and all of the defaults
    /// and must not find it.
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
    ///
    /// It goes the same way as an invite: `AppModel.handle`, the user's yes, `/healthz` and `/v1/auth/config`, then the
    /// sign-in screen. The code and the email wait in `AppModel.signIn`, and `SignInView` copies them into its fields.
    /// `RelayLink` has already put the email into lower case, so the reset names the account as the relay knows it.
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
    ///
    /// After the yes one request follows the other: the code is exchanged for a token, `/healthz` gives the relay its
    /// name, and `AppModel.finishSignIn` keeps both and lets `prepare` open a session. The exchange must carry the code
    /// and nothing else, not even an old token. `watchRoute` proves that the app goes to the tabs by itself.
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
    ///
    /// The first exchange fails as it does without a network, the second is answered. `AppModel.attemptContact` makes
    /// the second try by itself, because the address is local and the code is young; a phone waits two seconds in
    /// between, the bench does not wait at all. The notice of the first failure is gone once the sign-in has succeeded.
    @Test func aFirstRequestThatFailsSendsTheSameCodeAgain() async {
        relayExchanges(.failure(URLError(.notConnectedToInternet)), .json(Samples.authResult))
        let model = bench.model()
        await open(Self.appCode, in: model)
        model.pause()
        #expect(bench.sent("POST", "/v1/auth/exchange").map { $0.jsonBody?["code"] } == [Self.code, Self.code])
        #expect(model.route == .tabs && model.notice == nil)
    }

    /// A code nobody has looked at is still good: it is kept for the return to the app, and for Retry.
    ///
    /// Both automatic tries fail, so `AppModel.pendingContact` keeps the code, and the notice offers Retry. Then a good
    /// reply is scripted, but one failure still stands before it: `AppModel.sceneBecameActive`, the return to the app,
    /// runs into that one. `AppModel.retryContact`, the user's own tap, gets through. Every request must have carried
    /// the same code.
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
    ///
    /// The refusal names itself `code_invalid`, so `AppModel.reach` knows that the relay has looked at the code, and
    /// forgets the contact. After that there is nothing left for Retry or for the return to the app. The test calls
    /// both all the same: a good reply is scripted behind the refusal, and a second request would reach it.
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
    ///
    /// The front door is the Rust relay, which answers 502 by itself when it cannot reach the Python relay behind it.
    /// Its refusal has no `code` field, and by that `AppModel.reach` sees that the one-time code was not used: it keeps
    /// the contact and names the account service. Retry then sends the same code again, and the phone is signed in.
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
    ///
    /// No time really passes here: `Bench.advance` moves the clock that the model reads. The link is opened, 119
    /// seconds go by while the question is on screen, and after the yes the code is still tried twice, both times
    /// without a network. Two seconds later `AppModel.attemptContact` finds it too old, drops it and says so, and no
    /// request goes out any more.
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
