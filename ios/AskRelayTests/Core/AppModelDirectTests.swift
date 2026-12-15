//  AppModelDirectTests.swift — direct mode as the app model runs it: the switch, what it does to the relay in use, and
//  where the requests go. The engine that answers them inside the app is in DirectModeTests (Xcode only).

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The app without a relay in between. The scripted transport stands for the engine: it answers by path, and these
/// tests look at the address each request was for.
@MainActor
struct AppModelDirectTests {
    let bench = Bench()
    let page = Data("page-1".utf8)

    /// Scripts everything an ask in direct mode needs.
    private func engineIsUp() {
        bench.relayIsUp()
        bench.transport.on("POST", Bench.asksPath, .stream(Samples.askStreamLines))
    }

    /// The schemes of every request so far: "direct" stays inside the app, "http" leaves the phone.
    private var schemes: Set<String> { Set(bench.transport.requests.compactMap { $0.url?.scheme }) }

    // MARK: The switch

    /// The point of the mode: a phone that never saw a relay goes from the welcome screen to the camera, and is still
    /// there at the next launch. Nothing is put in the Keychain for it.
    @Test func aPhoneWithoutARelayCanAnswerDirectly() async {
        engineIsUp()
        let model = bench.model()
        let fired = watchRoute(model)
        await model.answerDirectly(true).value
        model.pause()
        #expect(fired.isSet && model.route == .tabs && model.activeRelay == .direct)
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty)
        let next = bench.model()
        #expect(next.isDirect && next.route == .tabs)

        await model.answerDirectly(false).value
        #expect(model.route == .welcome && bench.model().route == .welcome)
    }

    /// Every request of the mode is for the engine in the app. The relay's token goes with none of them.
    @Test func inDirectModeNoRequestGoesToTheRelay() async {
        engineIsUp()
        let model = bench.signedIn().model
        await model.answerDirectly(true).value
        await model.ask(jpegs: [page], tapped: .now).value
        model.pause()
        #expect(model.asks.first?.phase == .done && model.asks.first?.answers.map(\.answer) == ["B"])
        #expect(bench.sent("POST", Bench.asksPath).count == 1 && schemes == ["direct"])
        #expect(bench.transport.requests.allSatisfy { bench.bearer($0) != "Bearer tok-1" })
    }

    /// Off again: the relay that was in use is back, with a session of its own and none of the cards.
    @Test func turningItOffGoesBackToTheRelayThatWasInUse() async {
        engineIsUp()
        let (model, relay) = bench.signedIn()
        await model.answerDirectly(true).value
        await model.ask(jpegs: [page], tapped: .now).value
        #expect(model.asks.count == 1)

        await model.answerDirectly(false).value
        model.pause()
        #expect(!model.isDirect && model.activeRelay == relay && model.asks.isEmpty && model.route == .tabs)
        #expect(bench.bearer(bench.sent("POST", "/v1/sessions").last) == "Bearer tok-1")
    }

    /// A switch that is already there: the session and its cards must survive it.
    @Test func theSameChoiceAgainChangesNothing() async {
        engineIsUp()
        let model = bench.model()
        await model.answerDirectly(true).value
        await model.ask(jpegs: [page], tapped: .now).value
        await model.answerDirectly(true).value
        model.pause()
        #expect(model.asks.count == 1 && bench.sent("POST", "/v1/sessions").count == 1)
    }

    // MARK: Beside the saved relays

    /// Whoever picks a relay, or pairs with one, wants that relay to answer.
    @Test func choosingARelayEndsDirectMode() async throws {
        engineIsUp()
        let (model, relay) = bench.signedIn()
        await model.answerDirectly(true).value
        await model.select(relay).value
        #expect(!model.isDirect && model.activeRelay == relay && !bench.model().isDirect)

        await model.answerDirectly(true).value
        let link = "askrelay://pair?url=http%3A%2F%2Fmac.local%3A8000&token=0123456789abcdef0123456789abcdef&name=New"
        await model.handle(link: URL(string: link)!).value
        await model.confirmPendingLink().value  // another user's link to this relay waits for the yes
        #expect(!model.isDirect && model.activeRelay?.name == "New")

        await model.answerDirectly(true).value
        let result = try Wire.decoder.decode(AuthResult.self, from: Data(Samples.authResult.utf8))
        await model.finishSignIn(result, at: Bench.secure, name: "Office", kind: "mac")
        model.pause()
        #expect(!model.isDirect && model.activeRelay?.name == "Office")
    }

    /// The relay in use before is only remembered: removing it must not touch the questions asked directly.
    @Test func removingARelayLeavesDirectModeAlone() async {
        engineIsUp()
        let (model, relay) = bench.signedIn()
        await model.answerDirectly(true).value
        await model.ask(jpegs: [page], tapped: .now).value
        model.remove(relay)
        #expect(model.relays.isEmpty && bench.secrets.all.isEmpty)
        #expect(model.isDirect && model.route == .tabs && model.asks.count == 1 && model.warmTask?.isCancelled == false)
        model.pause()
    }

    /// The sign-in screen of a relay this phone was signed out of stays away, at once and at the next launch.
    @Test func aSignedOutRelayDoesNotAskForASignIn() async {
        engineIsUp()
        bench.save(RelayProfile(name: "Studio", kind: "mac", baseURL: Bench.mac), token: nil)
        let model = bench.model()
        #expect(model.route == .signIn)
        await model.answerDirectly(true).value
        model.pause()
        #expect(model.signIn == nil && model.route == .tabs && bench.model().route == .tabs)
        await model.answerDirectly(false).value
        #expect(model.route == .signIn)
    }

    /// An address that never answered is given up, or its relay could still put a sign-in over the camera.
    @Test func aRelayStillBeingReachedIsGivenUp() async throws {
        var slow = FakeTransport.Reply.json(Bench.health)
        slow.delay = .seconds(30)
        bench.transport.on("GET", "/healthz", slow)
        engineIsUp()
        let model = bench.model()
        model.connect(to: "mac.local")
        for _ in 0..<2000 where bench.transport.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        #expect(model.isConnecting && model.pendingContact != nil)
        await model.answerDirectly(true).value
        model.pause()
        #expect(!model.isConnecting && model.pendingContact == nil && !model.canRetryContact)
        await model.sceneBecameActive().value
        #expect(model.route == .tabs && model.signIn == nil)
    }

    // MARK: The model behind it

    /// The session carries the names of the models: a new choice opens a new one at the next question. The cards stay.
    @Test func anotherModelIsUsedFromTheNextQuestion() async {
        engineIsUp()
        let model = bench.model()
        await model.answerDirectly(true).value
        await model.ask(jpegs: [page], tapped: .now).value
        model.modelSettingsChanged()
        #expect(model.asks.count == 1)
        await model.ask(jpegs: [page], tapped: .now).value
        model.pause()
        #expect(model.asks.count == 2 && bench.sent("POST", "/v1/sessions").count == 2)
    }

    // MARK: Words

    /// No sentence of the mode sends the user to a Mac or a relay that has no part in it.
    @Test func theWordsFitAPhoneThatAnswersByItself() async {
        engineIsUp()
        let model = bench.model()
        await model.answerDirectly(true).value
        model.pause()
        #expect(model.sendLabel == "Send" && !model.usesSubject && model.practicePageURL == nil)
        #expect(model.isDemoModel && model.llmNote?.contains("Direct mode") == true)
        #expect(model.llmNote?.contains(".env") == false)
        bench.transport.on("GET", "/v1/sessions", .status(404, detail: "this relay has no such route"))
        bench.transport.on("GET", "/v1/search", .status(404, detail: "this relay has no such route"))
        bench.transport.on(
            "GET", "/v1/sessions/\(Bench.sessionID)", .json(#"{"session":{"id":"\#(Bench.sessionID)"},"asks":[]}"#))
        await model.reloadHistory().value
        #expect(model.history.message?.hasPrefix("No history is kept here.") == true)
        await model.search("capitale").value
        #expect(model.history.searchMessage == "Search needs the Mac relay.")
    }
}
