//  AppModelAccountTests.swift — the signed-in account: its name, its password, signing out here
//  and everywhere, deleting it.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The account screen's calls, and what each one leaves on the phone.
@MainActor
struct AppModelAccountTests {
    let bench = Bench()

    /// What the account screen shows: the email, the passkeys, and whether there is a password.
    ///
    /// `Bench.signedIn` has stored a relay with the token `tok-1`, and `/v1/me` is scripted with an account that a real
    /// relay once sent. `AppModel.refreshAccount`, which the Settings tab calls when it appears, makes the request in a
    /// task, and the test waits for that task. The last check looks at the request itself: without the token a real
    /// relay would refuse it.
    @Test func theAccountIsFetchedWithTheToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("GET", "/v1/me", .json(Samples.mePasskeys))
        await model.refreshAccount().value
        #expect(
            model.account?.email == "u58b1c1fb59234e@example.org" && model.account?.passkeys.count == 1
                && model.account?.hasPassword == true)
        #expect(bench.bearer(bench.sent("GET", "/v1/me").first) == "Bearer tok-1")
    }

    /// An account that signs in on the relay's page has no password here: the screen says where it changes one, and the
    /// ways to sign in have words of their own.
    ///
    /// Swift Testing runs it once for each of five accounts, from one that signs in on the relay's page alone to a
    /// paired one without an email or a way in. Each account is built by hand, as `GET /v1/me` would bring it, and
    /// neither the model nor a relay takes part. `signsInOnline`, `methodsText` and `noPasswordNote` are the three
    /// values that `AccountView` reads. The last check compares only the beginning of the note, and for the accounts
    /// that must have none it expects nil.
    ///
    /// - Parameters:
    ///   - methods: `[String]`, as the relay lists them.
    ///   - email: `String?`
    ///   - online: `Bool`, whether the account signs in on the page only.
    ///   - text: `String`, what the screen shows for the methods.
    ///   - note: `String?`, how the sentence in place of the password form begins. nil: there is none.
    @Test(
        arguments: [
            (
                ["supabase"], "ada@example.com", true, "Google, Apple or email",
                "You sign in with Google, Apple or your email."
            ),
            (["password", "supabase"], "ada@example.com", false, "Password, Google, Apple or email", nil),
            (["password", "passkey"], "ada@example.com", false, "Password, Passkey", nil),
            (["google"], "ada@example.com", false, "Google", "This account has no password yet."),
            ([], nil, false, "Pairing QR code", nil),
        ] as [([String], String?, Bool, String, String?)])
    func theAccountSaysHowItSignsIn(methods: [String], email: String?, online: Bool, text: String, note: String?) throws
    {
        let account = Account(
            id: UUID(), name: "Ada", email: email, methods: methods, passkeys: [],
            createdAt: try Wire.decoder.decode([WireDate].self, from: Data(#"["2026-12-09T08:00:00Z"]"#.utf8))[0])
        #expect(account.signsInOnline == online && account.methodsText == text)
        #expect(account.noPasswordNote?.hasPrefix(note ?? "") == (note == nil ? nil : true))
    }

    /// The iPad relay and an older Mac relay have no `/v1/me`: no account to show, and the pairing token stays.
    ///
    /// It runs once with a 404 and once with a 405, the two ways a relay says that it has no such route.
    /// `AppModel.refreshAccount` then has no account to show and stays silent. After a refused token the same two
    /// answers would sign the phone out, in `AppModel.verdict`; here nothing was refused, so the tabs and the token
    /// must still be there.
    ///
    /// - Parameter status: `Int`, how such a relay answers `/v1/me`.
    @Test(arguments: [404, 405])
    func aRelayWithoutAccountsHasNoAccountAndKeepsItsToken(status: Int) async {
        let (model, _) = bench.signedIn(kind: "ipad")
        bench.transport.on("GET", "/v1/me", .status(status, detail: "this relay has no such route"))
        await model.refreshAccount().value
        #expect(model.account == nil && model.notice == nil && model.route == .tabs && bench.secrets.all.count == 1)
    }

    /// Trimmed on the way out, and the relay's own reply is what the screen shows. A blank name asks nothing.
    ///
    /// `AppModel.rename` tidies the name up with `SignInRules.name`, sends it, and puts the account from the reply into
    /// `AppModel.account`. The scripted reply carries another name on purpose, so that the test can tell what came back
    /// from what was typed. The second name is refused by the rules on the phone, and the count of requests proves that
    /// the relay was not asked.
    @Test func renamingSendsTheNewNameAndShowsWhatTheRelayKept() async {
        let (model, _) = bench.signedIn()
        bench.transport.on("PATCH", "/v1/me", .json(Samples.account))
        await model.rename(to: "  Ada  ").value
        #expect(
            bench.sent("PATCH", "/v1/me").first?.jsonBody == ["name": "Ada"] && model.account?.name == "Ada Lovelace")

        await model.rename(to: " ").value
        #expect(model.notice == .refused(.invalidName) && bench.sent("PATCH", "/v1/me").count == 1)
    }

    /// The old token dies with the old password: the phone swaps it in the model and in the secret store, or not at
    /// all.
    ///
    /// The scripted relay refuses the first attempt and accepts the second. After the refusal the old token must still
    /// be in use. After the success `AppModel.setToken` has put the new one into the model and the secret store, and
    /// `watchRoute` proves that the screens were told. A third password is too short, and `AppModel.problem` stops it
    /// on the phone.
    @Test func aNewPasswordComesWithANewTokenWhichIsKept() async {
        let (model, relay) = bench.signedIn()
        bench.transport.on(
            "POST", "/v1/me/password",
            .status(403, detail: "Wrong password.", code: "wrong_password"), .json(Samples.authResult))
        await model.changePassword(current: "a guess", new: "a new password").value
        #expect(model.notice == .refused(.wrongPassword) && model.tokens[relay.id] == "tok-1")

        let fired = watchRoute(model)
        await model.changePassword(current: "the old one", new: "a new password").value
        // `tokens` changed: the route was read again.
        #expect(model.notice == nil && model.route == .tabs && fired.isSet)
        #expect(
            model.tokens[relay.id] == Samples.token
                && bench.secrets.all == [StoredState.tokenKey(for: relay.id): Samples.token])
        let request = bench.sent("POST", "/v1/me/password").last
        #expect(request?.jsonBody == ["current_password": "the old one", "new_password": "a new password"])
        #expect(bench.bearer(request) == "Bearer tok-1")

        await model.changePassword(current: "the old one", new: "short").value
        #expect(model.notice == .refused(.weakPassword) && bench.sent("POST", "/v1/me/password").count == 2)
    }

    /// The relay's row stays for signing in again, also after the app is started anew.
    ///
    /// The test first brings the phone into full use, with a session from `AppModel.prepare` and an account from
    /// `AppModel.refreshAccount`. `AppModel.signOut` then clears everything at once and does not wait for the relay:
    /// the request that ends the session goes out beside it, in a task of its own. The second model at the end is the
    /// next start of the app, which opens on the sign-in screen.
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

    /// In that order: while the relay does not answer, the phone stays signed in.
    ///
    /// The first request is scripted to time out, so `AppModel.signOutEverywhere` only says that the relay is offline.
    /// At the second try the relay ends every token of the account and answers with a new one, which the phone throws
    /// away. Only then does `AppModel.endSignIn` remove the old token and bring up the sign-in screen. The last check
    /// is that both requests carried the old token.
    @Test func signingOutEverywhereRotatesThenForgetsTheTokenHereToo() async {
        let (model, relay) = bench.signedIn()
        bench.transport.on("POST", "/v1/me/tokens/rotate", .failure(URLError(.timedOut)), .json(Samples.authResult))
        await model.signOutEverywhere().value
        // Nothing happened: still signed in.
        #expect(model.notice == .offline && model.route == .tabs && model.tokens[relay.id] == "tok-1")

        let fired = watchRoute(model)
        await model.signOutEverywhere().value
        #expect(fired.isSet && model.route == .signIn && model.relays == [relay])
        #expect(model.tokens.isEmpty && bench.secrets.all.isEmpty)  // the new token the relay answered with is not kept
        #expect(bench.sent("POST", "/v1/me/tokens/rotate").allSatisfy { bench.bearer($0) == "Bearer tok-1" })
    }

    /// A wrong password changes nothing; the right one leaves the phone as before the first relay.
    ///
    /// The scripted relay refuses the first password and answers the second with an empty 204. After the refusal
    /// `AppModel.deleteAccount` only shows the reason. After the success it calls `AppModel.remove`, which takes the
    /// relay and its token off the phone, and the test looks for both in the model, in the secret store and in the
    /// stored defaults.
    @Test func deletingTheAccountRemovesTheRelayAndItsToken() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "POST", "/v1/me/delete", .status(403, detail: "Wrong password.", code: "wrong_password"), .status(204))
        await model.deleteAccount(currentPassword: "a guess").value
        #expect(model.notice == .refused(.wrongPassword) && model.route == .tabs && model.relays.count == 1)

        let fired = watchRoute(model)
        await model.deleteAccount(currentPassword: "the right one").value
        #expect(
            fired.isSet && model.route == .welcome && model.relays.isEmpty && bench.secrets.all.isEmpty
                && model.account == nil)
        #expect(bench.sent("POST", "/v1/me/delete").last?.jsonBody == ["current_password": "the right one"])
        #expect(StoredState.relays(in: bench.defaults).isEmpty)
    }

    /// The front door's 502 is told as what it is, not as a refusal of the new name.
    ///
    /// On the Mac the Rust relay stands in front and passes the account routes on to the Python relay. When that one is
    /// not running the phone gets this 502, and `AppModel.failed` has a notice of its own for it. The phone stays
    /// signed in, because a relay in trouble says nothing about the token.
    @Test func anAccountServiceThatIsDownIsNamed() async {
        let (model, _) = bench.signedIn()
        bench.transport.on(
            "PATCH", "/v1/me", .status(502, detail: "the Python relay does not answer at http://127.0.0.1:8001"))
        await model.rename(to: "Ada").value
        #expect(model.notice == .accountServiceDown && model.route == .tabs)
    }
}
