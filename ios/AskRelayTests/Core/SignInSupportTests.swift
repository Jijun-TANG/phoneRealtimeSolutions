//  SignInSupportTests.swift — the two vectors shared with the relay (nonce hash, PKCE), random
//  values, Google's OAuth requests, the relay's web sign-in page, and the rules for an email, a
//  name and a password.

import Foundation
import Testing

@testable import AskRelay

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The verifier and challenge of RFC 7636, appendix B.
private let rfcVerifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
private let rfcChallenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
/// The nonce vector shared with the relay: the same one is in relay-py/tests/accounts/test_rules.py.
private let testNonce = "askrelay-test-nonce"
private let testNonceHash = "1262ac261efcc698e471521f27927d2976a0d2ebb7abf695381635d5882f39cf"
private let testState = "c3RhdGUtb2YtdGhpcy1hdHRlbXB0LTAxMjM0NTY3ODk"

/// Makes a URL for a test.
///
/// The tests of `GoogleSignIn.reply` and `PageSignIn` make their addresses with it, the relay's address of `PageSignIn`
/// included. A text that is no address does not stop the run: a test that expects a code then fails like any other.
///
/// - Parameter text: `String`.
/// - Returns: `URL`, `/` for a text that is none, which no sign-in accepts.
private func url(_ text: String) -> URL {
    URL(string: text) ?? URL(fileURLWithPath: "/")
}

/// The hashes and the random values every sign-in is made of.
struct SignInSupportTests {
    /// Always the same 64 bits: what a random value is made of, made visible.
    private struct Fixed: RandomNumberGenerator {
        let bits: UInt64
        /// The same number at every call.
        ///
        /// `SignInSupport.randomToken` takes its bytes from the generator through `UInt8.random`, and with this one
        /// every byte comes out the same. With every bit zero, or every bit one, `aRandomTokenIs32BytesAsBase64URL` can
        /// write the expected text down in advance.
        ///
        /// - Returns: `UInt64`.
        mutating func next() -> UInt64 { bits }
    }

    /// The app gives Apple and Google the hash, the relay hashes the nonce itself: both must come to the same text.
    ///
    /// `test_nonce_hash_vector_shared_with_the_swift_tests` in the Python relay checks the same nonce against the same
    /// hash, with Python's own library. The second line is the published hash of nothing at all. The third shows that
    /// one space more gives another result, so the phone must hash the nonce exactly as it came.
    @Test func theNonceHashIsTheVectorSharedWithTheRelay() {
        #expect(SignInSupport.nonceHash(testNonce) == testNonceHash)
        #expect(SignInSupport.nonceHash("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // The bytes are the UTF-8 of the string exactly as the relay sent it: nothing is trimmed or decoded.
        #expect(SignInSupport.nonceHash(testNonce + " ") != testNonceHash)
    }

    /// The published pair: any other PKCE implementation, the relay's too, gives the same challenge.
    ///
    /// RFC 7636 is the standard of PKCE, and its appendix gives this pair. `test_app_codes.py` checks the same pair
    /// with `pkce_ok` in the Python relay, so the tests of both sides hold phone and relay to the same challenge.
    @Test func pkceIsTheVectorOfRFC7636() {
        #expect(SignInSupport.pkceChallenge(for: rfcVerifier) == rfcChallenge)
    }

    /// All bits zero, then all bits one: the length and the last character show how many bytes there are.
    ///
    /// It hands `SignInSupport.randomToken` the generator `Fixed`, once with every bit zero and once with every bit
    /// one. 32 bytes need 43 characters of six bits each, and the last character holds only four of them, which is why
    /// it is `8` and not `_`.
    @Test func aRandomTokenIs32BytesAsBase64URL() {
        var zeros = Fixed(bits: 0)
        var ones = Fixed(bits: .max)
        #expect(SignInSupport.randomToken(using: &zeros) == String(repeating: "A", count: 43))
        #expect(SignInSupport.randomToken(using: &ones) == String(repeating: "_", count: 42) + "8")
    }

    /// With the system's generator: fifty values, no two alike, and nothing a URL would have to escape.
    ///
    /// Here the generator of the system works, as in the app. Fifty values with no two alike show that each call draws
    /// new bytes. The alphabet is the one RFC 7636 allows for a verifier, and a `state` needs the same, because it
    /// travels in an address as it is.
    @Test func randomTokensDifferAndFitAVerifierAndAState() {
        let tokens = (0..<50).map { _ in SignInSupport.randomToken() }
        #expect(Set(tokens).count == 50)
        let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        // RFC 7636: 43 to 128 unreserved characters.
        #expect(tokens.allSatisfy { $0.count == 43 && $0.allSatisfy(alphabet.contains) })
    }
}

/// One Google sign-in, from the address of the sheet to the ID token. Nothing is sent to Google.
struct GoogleSignInTests {
    private let clientID = "1234567890-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.com"
    private let scheme = "com.googleusercontent.apps.1234567890-abcdefghijklmnopqrstuvwxyz012345"

    /// A sign-in whose random values are fixed, so that its URLs can be compared whole.
    ///
    /// Most tests of `GoogleSignIn` start with it. The verifier and the challenge are the pair of RFC 7636, the nonce
    /// and its hash the example of the relay's tests, so every expected text can be written out whole. A client id that
    /// `GoogleSignIn.init` refused would end the test right here.
    ///
    /// - Returns: `GoogleSignIn`.
    /// - Throws: when the client id is refused, which fails the test.
    private func attempt() throws -> GoogleSignIn {
        try #require(GoogleSignIn(clientID: clientID, nonce: testNonce, verifier: rfcVerifier, state: testState))
    }

    /// The whole address, character for character, and what must not be in it.
    ///
    /// `attempt` builds the address that `signInWithGoogle` would hand to the web sheet, and nothing is sent. The whole
    /// address is compared character for character, the order of its fields included. Then the two secrets are looked
    /// for in it, the verifier and the nonce: Google gets only the challenge and the hash. The last check shows that
    /// the value keeps the four it was made with, for `reply` and `tokenRequest` later.
    @Test func theSheetOpensGooglesPageWithTheChallengeTheStateAndTheHashedNonce() throws {
        let google = try attempt()
        let opened = google.authorizationURL.absoluteString
        #expect(
            opened == "https://accounts.google.com/o/oauth2/v2/auth?client_id=\(clientID)"
                + "&redirect_uri=\(scheme)%3A%2Foauth2redirect&response_type=code&scope=openid%20email%20profile"
                + "&code_challenge=\(rfcChallenge)&code_challenge_method=S256&state=\(testState)&nonce=\(testNonceHash)"
        )
        // Google gets the hash of the nonce and the challenge of the verifier, never the two themselves.
        #expect(!opened.contains(rfcVerifier) && !opened.contains(testNonce))
        #expect(queryFields(of: opened)?["scope"] == "openid email profile")
        #expect(
            google.clientID == clientID && google.nonce == testNonce && google.verifier == rfcVerifier
                && google.state == testState)
    }

    /// The scheme the sheet waits for comes from the client id: there is nothing to set up in the app.
    ///
    /// `SignInView.openWebSheet` waits for the scheme, and Google is sent back to the redirect, which `reply` compares
    /// and `tokenRequest` names again later. Both are checked against the client id of `attempt`.
    @Test func theRedirectIsTheReversedClientID() throws {
        let google = try attempt()
        #expect(google.callbackScheme == scheme)
        #expect(google.redirectURI == scheme + ":/oauth2redirect")
    }

    /// The values nobody passes in are fresh, and the two of one attempt differ too.
    ///
    /// Two values are made the way `signInWithGoogle` makes them, without a verifier or a `state` passed in, so
    /// `SignInSupport.randomToken` fills both. The secrets differ from one value to the other and within one, and each
    /// has the 43 characters of 32 random bytes. `PageSignInTests` has a test of the same name for the relay's page.
    @Test func everyAttemptHasItsOwnVerifierAndState() throws {
        let first = try #require(GoogleSignIn(clientID: clientID, nonce: testNonce))
        let second = try #require(GoogleSignIn(clientID: clientID, nonce: testNonce))
        #expect(first.verifier != second.verifier && first.state != second.state && first.verifier != first.state)
        #expect(first.verifier.count == 43 && first.state.count == 43 && first != second)
    }

    /// Only `<digits>-<lower-case letters and digits>` with Google's ending: the id becomes a URL scheme.
    ///
    /// Swift Testing runs it once for each text, and `GoogleSignIn.init` must answer every one with nil. In
    /// `signInWithGoogle` that ends the attempt with the sentence that the relay does not offer this way to sign in.
    /// The relay's `config.py` refuses to start with such a `GOOGLE_CLIENT_ID` too.
    ///
    /// - Parameter clientID: `String`.
    @Test(arguments: [
        "", "1234567890", "apps.googleusercontent.com", ".apps.googleusercontent.com", "1234567890-abc",
        "-abc.apps.googleusercontent.com", "1234567890-.apps.googleusercontent.com",
        "1234567890-ABC.apps.googleusercontent.com", "12a4-abc.apps.googleusercontent.com",
        "1234567890-abc-def.apps.googleusercontent.com", "1234567890_abc.apps.googleusercontent.com",
        "1234567890-abc.apps.googleusercontent.com.evil.example", "1234567890-abc.apps.googleusercontent.com ",
        "1234567890-a/b.apps.googleusercontent.com", "1234567890-abc.APPS.googleusercontent.com",
    ])
    func aClientIDThatIsNotAnIOSClientIDIsRefused(clientID: String) {
        #expect(GoogleSignIn(clientID: clientID, nonce: testNonce) == nil)
    }

    /// The `state` must be there, once, and be ours, at the very address the sheet was told to wait for.
    ///
    /// Each line hands `GoogleSignIn.reply` an address as the sheet could bring it back. The first two are good:
    /// Google's real form with more fields, and the scheme in capitals. Then come wrong values of `state`, a `state`
    /// given twice, a missing or empty code, and last other addresses, the relay's own link among them. All of them
    /// must give `invalid`, so that `signInWithGoogle` never trades their code.
    @Test func theCodeIsTakenOnlyFromTheRedirectOfThisAttempt() throws {
        let google = try attempt()
        let redirect = scheme + ":/oauth2redirect"
        #expect(
            google.reply(
                from: url(
                    "\(redirect)?state=\(testState)&code=4%2F0AeanS0a-x_Y&scope=email%20profile%20openid&authuser=0&prompt=consent"
                ))
                == .code("4/0AeanS0a-x_Y"))
        #expect(google.reply(from: url("\(redirect.uppercased())?code=abc&state=\(testState)")) == .code("abc"))
        // Another state: the redirect of another attempt, or of somebody else.
        #expect(google.reply(from: url("\(redirect)?state=\(testState)x&code=abc")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?state=&code=abc")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?code=abc")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?state=\(testState)&state=\(testState)&code=abc")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?state=\(testState)")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?state=\(testState)&code=")) == .invalid)
        // Another address.
        #expect(google.reply(from: url("\(scheme):/elsewhere?state=\(testState)&code=abc")) == .invalid)
        #expect(google.reply(from: url("\(scheme)x:/oauth2redirect?state=\(testState)&code=abc")) == .invalid)
        #expect(google.reply(from: url("askrelay://auth?state=\(testState)&code=abc")) == .invalid)
        #expect(google.reply(from: url(redirect)) == .invalid)
    }

    /// A refusal ends the attempt without a word, so one with a foreign `state` must not be believed.
    ///
    /// In `signInWithGoogle` a refusal ends the attempt without a word. With the `state` of this attempt it is
    /// believed, even when a code stands beside it. Without that `state` it is `invalid`, and the user is told that
    /// Google did not complete the sign-in.
    @Test func aRefusalIsOnlyBelievedWithTheStateOfThisAttempt() throws {
        let google = try attempt()
        let redirect = scheme + ":/oauth2redirect"
        #expect(google.reply(from: url("\(redirect)?error=access_denied&state=\(testState)")) == .refused)
        #expect(google.reply(from: url("\(redirect)?error=access_denied&state=\(testState)&code=abc")) == .refused)
        #expect(google.reply(from: url("\(redirect)?error=access_denied")) == .invalid)
        #expect(google.reply(from: url("\(redirect)?error=access_denied&state=other")) == .invalid)
    }

    /// An iOS client has no secret to send: the verifier proves that the code was asked for here.
    ///
    /// `tokenRequest` only builds the request here; in the app `signInWithGoogle` hands it to the transport. The body
    /// is compared character for character, with the slash of Google's code escaped. There is no header with a token
    /// and no client secret, and the nonce, which is for the relay, is not in it either.
    @Test func theCodeIsExchangedWithTheVerifierAndNoSecret() throws {
        let google = try attempt()
        let request = google.tokenRequest(code: "4/0AeanS0a-x_Y")
        #expect(request.url?.absoluteString == "https://oauth2.googleapis.com/token" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(
            request.bodyText == "client_id=\(clientID)&code=4%2F0AeanS0a-x_Y&code_verifier=\(rfcVerifier)"
                + "&grant_type=authorization_code&redirect_uri=\(scheme)%3A%2Foauth2redirect")
        #expect(!request.bodyText.contains("client_secret") && !request.bodyText.contains(testNonce))
    }

    /// The access and refresh tokens are passed over, and a reply without a usable ID token gives nil.
    ///
    /// The first reply has the shape of Google's, and only its ID token comes out of it. Then come an error, an empty
    /// or a wrong value, a list and texts that are no JSON object: `idToken` gives nil for each, and in the app
    /// `signInWithGoogle` then says that Google did not complete the sign-in.
    @Test func onlyTheIDTokenOfGooglesReplyIsRead() {
        let reply =
            #"{"access_token": "ya29.a0Af", "expires_in": 3599, "refresh_token": "1//0g", "scope": "openid email", "token_type": "Bearer", "id_token": "aaa.bbb.ccc"}"#
        #expect(GoogleSignIn.idToken(inTokenReply: Data(reply.utf8)) == "aaa.bbb.ccc")
        for wrong in [
            #"{"error": "invalid_grant", "error_description": "Bad Request"}"#, #"{"id_token": ""}"#,
            #"{"id_token": 7}"#,
            #"{"id_token": null}"#, #"["aaa.bbb.ccc"]"#, "aaa.bbb.ccc", "",
        ] {
            #expect(GoogleSignIn.idToken(inTokenReply: Data(wrong.utf8)) == nil)
        }
    }
}

/// One sign-in on the relay's own page, from the address of the sheet to the code it hands back.
struct PageSignInTests {
    private let code = "o3mYlWqUip7DXWE9I9xLkc01AdKu1ap53IJlAoQ2nkI"

    /// Both are in the fragment, which a browser does not send, and the verifier is nowhere in the address.
    ///
    /// `PageSignIn.init` makes the address that `signInOnPage` would open, with the pair of RFC 7636 and a fixed
    /// `state`, so that it can be written out whole. On the page `boot` reads the two values from there, and
    /// `openForApp` checks their form. The scheme `askrelay` is the one the sheet waits for, the same as that of the
    /// app's own links.
    @Test func theSheetOpensTheRelaysPageWithTheChallengeAndTheState() throws {
        let passkey = try #require(
            PageSignIn(relay: url("https://mac.tailnet.ts.net"), verifier: rfcVerifier, state: testState))
        #expect(
            passkey.url.absoluteString
                == "https://mac.tailnet.ts.net/#app_challenge=\(rfcChallenge)&app_state=\(testState)")
        #expect(passkey.verifier == rfcVerifier && passkey.state == testState)
        #expect(PageSignIn.callbackScheme == "askrelay")
        // The verifier stays on the phone: the relay only gets it with the code, at the exchange.
        #expect(!passkey.url.absoluteString.contains(rfcVerifier))
        // The page reads the fragment and removes it: nothing of it reaches the relay's log.
        #expect(passkey.url.query == nil)
    }

    /// One slash before the fragment, however the address was stored.
    ///
    /// A relay's address may be stored with a slash at the end or without one. `RelayAddress.page` drops it before it
    /// adds the rest, so both give the same value, with exactly one slash before the #.
    @Test func theRelaysAddressIsUsedWithOrWithoutItsSlash() throws {
        let plain = try #require(
            PageSignIn(relay: url("http://localhost:8000"), verifier: rfcVerifier, state: testState))
        let slashed = try #require(
            PageSignIn(relay: url("http://localhost:8000/"), verifier: rfcVerifier, state: testState))
        #expect(
            plain.url.absoluteString == "http://localhost:8000/#app_challenge=\(rfcChallenge)&app_state=\(testState)")
        #expect(plain == slashed)
    }

    /// Fresh values each time, and the address carries the challenge of this attempt's verifier.
    ///
    /// Two values are made as `signInOnPage` makes them, so `SignInSupport.randomToken` fills the verifier and the
    /// `state`. They differ, and the end of each address holds the challenge of its own verifier, which `pkce_ok` in
    /// the Python relay compares with that verifier later.
    @Test func everyAttemptHasItsOwnVerifierAndState() throws {
        let first = try #require(PageSignIn(relay: url("https://mac.tailnet.ts.net")))
        let second = try #require(PageSignIn(relay: url("https://mac.tailnet.ts.net")))
        #expect(first.verifier != second.verifier && first.state != second.state && first.url != second.url)
        #expect(
            first.url.absoluteString.hasSuffix(
                "#app_challenge=\(SignInSupport.pkceChallenge(for: first.verifier))&app_state=\(first.state)"))
    }

    /// In either order of the fields; a foreign `state`, a missing field or another kind of link gives nothing.
    ///
    /// Each line hands `PageSignIn.reply` an address as the sheet could bring it back. Only the two with this `state`
    /// give the code, in either order of their fields. A changed `state`, a missing field, the link of a closed page, a
    /// link of another kind and an https address all give `invalid`, and `signInOnPage` then sends nothing to the
    /// relay.
    @Test func theCodeIsTakenOnlyWithTheStateOfThisAttempt() throws {
        let passkey = try #require(
            PageSignIn(relay: url("https://mac.tailnet.ts.net"), verifier: rfcVerifier, state: testState))
        #expect(passkey.reply(from: url("askrelay://auth?code=\(code)&state=\(testState)")) == .code(code))
        #expect(passkey.reply(from: url("askrelay://auth?state=\(testState)&code=\(code)")) == .code(code))
        #expect(passkey.reply(from: url("askrelay://auth?code=\(code)&state=\(testState)x")) == .invalid)
        #expect(
            passkey.reply(from: url("askrelay://auth?code=\(code)&state=\(String(testState.reversed()))")) == .invalid)
        #expect(passkey.reply(from: url("askrelay://auth?code=\(code)")) == .invalid)
        #expect(passkey.reply(from: url("askrelay://auth?state=\(testState)")) == .invalid)
        #expect(passkey.reply(from: url("askrelay://auth?done=1")) == .invalid)
        #expect(passkey.reply(from: url("askrelay://account?url=https://mac.tailnet.ts.net&code=\(code)")) == .invalid)
        #expect(passkey.reply(from: url("https://mac.tailnet.ts.net/auth?code=\(code)&state=\(testState)")) == .invalid)
    }
}

/// The relay's rules for an email, a name and a password, checked on the phone so that a typo costs no request.
struct SignInRulesTests {
    /// One spelling for one account, and 254 characters at most.
    ///
    /// `SignInRules.email` gives what `signInWithEmail`, `signUp` and `resetPassword` send in place of what was typed.
    /// Accents stay, and 254 characters are tried from both sides of the limit. The relay's own rule, `clean_email`,
    /// has its test in `test_rules.py`.
    @Test func anEmailIsStrippedAndLowerCased() {
        #expect(SignInRules.email("  Ada@Example.COM \n") == "ada@example.com")
        #expect(SignInRules.email("ada.lovelace+quiz@mail.example.co.uk") == "ada.lovelace+quiz@mail.example.co.uk")
        #expect(SignInRules.email("Léa@Exämple.fr") == "léa@exämple.fr")
        let local = String(repeating: "a", count: 242)
        #expect(SignInRules.email(local + "@example.com")?.count == 254)
        #expect(SignInRules.email(local + "a@example.com") == nil)
    }

    /// Also the characters nobody can see: a tab, a no-break space, a zero-width space, a change of text direction.
    ///
    /// Swift Testing runs it once for each text. Each would make `signInWithEmail`, `signUp` or `resetPassword` stop at
    /// `refuse` with the sentence that this does not look like an email address, before any request. For `RelayLink` a
    /// reset link with such an email is no link at all.
    ///
    /// - Parameter text: `String`, as typed.
    @Test(arguments: [
        "", "   ", "ada", "ada@", "@example.com", "ada@example", "ada@@example.com", "ada@example.com@example.com",
        "ada lovelace@example.com", "ada@exam ple.com", "ada\t@example.com", "ada@exam\nple.com",
        "ada\u{a0}l@example.com",
        "ada\u{200b}@example.com", "ada\u{202e}@example.com", "ada\u{7f}@example.com",
    ])
    func whatIsNotAnEmailIsRefused(text: String) {
        #expect(SignInRules.email(text) == nil)
    }

    /// Accents and emoji are welcome; line breaks, tabs and invisible characters are not.
    ///
    /// `SignInRules.name` checks the name of a new account, a new name from Settings and the name in a pairing link.
    /// The count is in code points, as Python counts, so an accent written as a mark of its own counts once more. Line
    /// breaks, tabs, invisible characters and those for private use are refused by `isPrintable`.
    @Test func aNameIsStrippedAndHasOneToEightyPrintableCharacters() {
        #expect(SignInRules.name("  Ada Lovelace \n") == "Ada Lovelace")
        #expect(SignInRules.name("Léa 🙂") == "Léa 🙂")
        #expect(SignInRules.name("X") == "X")
        #expect(SignInRules.name(String(repeating: "é", count: 80))?.count == 80)
        #expect(SignInRules.name(String(repeating: "é", count: 81)) == nil)
        // Counted as the relay counts, in code points: 41 letters, each with a separate accent, are 82.
        #expect(SignInRules.name(String(repeating: "e\u{301}", count: 40)) != nil)
        #expect(SignInRules.name(String(repeating: "e\u{301}", count: 41)) == nil)
        for wrong in [
            "", "   ", "\n", "Ada\tLovelace", "Ada\nLovelace", "Ada\u{a0}Lovelace", "Ada\u{202e}", "Ada\u{0}",
            "Ada\u{2028}L", "Ada\u{e000}",
        ] {
            #expect(SignInRules.name(wrong) == nil)
        }
    }

    /// The limits from both sides, counted the way the relay counts.
    ///
    /// `SignInRules.passwordProblem` is tried at both limits, 7 and 8 characters, 128 and 129. NFKC comes before the
    /// count, as in `new_password` of the Python relay: a ligature counts as two letters, a full-width digit as a
    /// digit. Flags and emoji show that the count is in code points, not in what the eye sees.
    @Test func aPasswordHasEightTo128CharactersOnceNormalised() {
        #expect(SignInRules.passwordProblem("1234567") == .tooShort)
        #expect(SignInRules.passwordProblem("") == .tooShort)
        #expect(SignInRules.passwordProblem("12345678") == nil)
        #expect(SignInRules.passwordProblem("correct horse battery staple") == nil)
        #expect(SignInRules.passwordProblem(String(repeating: "x", count: 128)) == nil)
        #expect(SignInRules.passwordProblem(String(repeating: "x", count: 129)) == .tooLong)
        // NFKC first, as the relay does: the ligature "ﬁ" is two letters, full-width digits are digits.
        #expect(SignInRules.passwordProblem("\u{fb01}123456") == nil)
        #expect(SignInRules.passwordProblem("\u{fb01}12345") == .tooShort)
        #expect(SignInRules.passwordProblem("１２３４５６７８") == nil)
        #expect(SignInRules.passwordProblem(String(repeating: "\u{fb01}", count: 64)) == nil)
        #expect(SignInRules.passwordProblem(String(repeating: "\u{fb01}", count: 65)) == .tooLong)
        // Code points, not what the eye counts: four flags are eight.
        #expect(SignInRules.passwordProblem("🇫🇷🇫🇷🇫🇷🇫🇷") == nil)
        #expect(SignInRules.passwordProblem("🙂🙂🙂🙂🙂🙂🙂") == .tooShort)
    }

    /// Compared without case, and only when the email is known.
    ///
    /// The email is compared without case and without the spaces around it, as `new_password` in the Python relay
    /// compares. Without an email there is nothing to compare, as for an account made by pairing. The last line shows
    /// which problem is named when there are two: `AppModel.problem` gets only that one.
    @Test func aPasswordIsNotTheEmail() {
        #expect(SignInRules.passwordProblem("ada@example.com", email: "ada@example.com") == .sameAsEmail)
        #expect(SignInRules.passwordProblem("Ada@Example.com", email: " ADA@example.com ") == .sameAsEmail)
        #expect(SignInRules.passwordProblem("ada@example.com1", email: "ada@example.com") == nil)
        #expect(SignInRules.passwordProblem("ada@example.com", email: nil) == nil)
        // The first problem is the one named.
        #expect(SignInRules.passwordProblem("a@b.c", email: "a@b.c") == .tooShort)
    }
}
