//  SignInSupport.swift — the parts of signing in that need no screen: random values, PKCE, the
//  provider nonce, Google's OAuth requests, the relay's web sign-in page, and the relay's rules
//  for an email, a name and a password.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The random values and the hashes of a sign-in.
enum SignInSupport {
    /// Makes a value nobody can guess: a PKCE verifier, an OAuth `state`.
    ///
    /// `GoogleSignIn` and `PageSignIn` call it twice for each attempt. One value is the verifier, the secret of the
    /// attempt, which stays on the phone until a code is exchanged. The other is the `state`: it goes out with the
    /// address of the page and has to come back unchanged. The random numbers come from the system, and the other
    /// `randomToken` makes the text of them.
    ///
    /// - Returns: `String`, 32 random bytes as 43 base64url characters.
    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomToken(using: &generator)
    }

    /// The same from a given generator, so that a test knows what comes out.
    ///
    /// In the app only the plain `randomToken` calls it, with the generator of the system. `SignInSupportTests` hands
    /// it `Fixed`, whose bits never change, and compares the whole text. Nobody can try out 32 random bytes, and
    /// `base64URL` writes them in characters that need no escaping in an address.
    ///
    /// - Parameter generator: `inout some RandomNumberGenerator`
    /// - Returns: `String`, 43 base64url characters.
    static func randomToken(using generator: inout some RandomNumberGenerator) -> String {
        (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }.base64URL
    }

    /// Makes the PKCE challenge of a verifier: S256, RFC 7636 §4.2.
    ///
    /// PKCE is a rule that makes a code useless to anybody but the one who asked for it. `GoogleSignIn` puts the
    /// challenge into the address of Google's page and `PageSignIn` into that of the relay's page, before the sheet
    /// opens. The verifier follows later together with the code, to Google or through `RelayClient.exchange` to the
    /// relay. There `pkce_ok` hashes it in the same way and compares.
    ///
    /// - Parameter verifier: `String`, which stays on the phone until the code is exchanged.
    /// - Returns: `String`, base64url of the verifier's SHA-256.
    static func pkceChallenge(for verifier: String) -> String {
        SHA256.digest(verifier.utf8).base64URL
    }

    /// Hashes the relay's nonce: what Apple and Google get as `nonce`.
    ///
    /// The relay gets the nonce itself back with the ID token, hashes it the same way and compares with the token's
    /// `nonce` claim.
    ///
    /// A nonce is a random text that is good for one sign-in. `refreshChallenge` hashes the one for Apple as soon as it
    /// has arrived, and `GoogleSignIn` the other when it writes the address of Google's page. A token that was made for
    /// another sign-in carries another hash, so the relay refuses it. `nonce_hash` in the Python relay does the same as
    /// this, and a test on each side holds both to one example.
    ///
    /// - Parameter nonce: `String`, exactly as the relay sent it.
    /// - Returns: `String`, lowercase hex of SHA-256 over its UTF-8 bytes.
    static func nonceHash(_ nonce: String) -> String {
        SHA256.digest(nonce.utf8).hex
    }
}

/// What a web sign-in sheet came back with.
enum WebSignInReply: Equatable, Sendable {
    case code(String)
    case refused  // the provider said no (`error=…`): nothing went wrong, nothing to continue
    case invalid  // not the redirect of this attempt (another `state`, another address): never use it
}

// MARK: - Google

/// One Google sign-in: authorization code with PKCE, `state` and `nonce`, through the system web
/// sign-in sheet. No SDK and no client secret (an iOS OAuth client has none). Only the ID token of
/// the reply is read: the access and refresh tokens are never kept.
struct GoogleSignIn: Equatable, Sendable {
    static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    private static let clientIDSuffix = ".apps.googleusercontent.com"

    let clientID: String
    let nonce: String  // the relay's nonce, as received
    let verifier: String
    let state: String
    /// Where the sheet opens: Google's consent page.
    let authorizationURL: URL

    /// Starts an attempt: makes the address of Google's consent page.
    ///
    /// nil unless `clientID` is an iOS client id, `<digits>-<lower-case letters and digits>.apps.googleusercontent.com`
    /// (the relay refuses to start with anything else).
    ///
    /// `signInWithGoogle` makes one for each attempt, as soon as the relay has given its nonce. The verifier and the
    /// `state` are new each time, unless a test passes its own. Only the challenge, the `state` and the hash of the
    /// nonce go into the address; verifier and nonce stay in this value until the sheet is back. Nothing is sent here:
    /// the web sheet opens `authorizationURL` next. When nil comes out, the attempt ends with the sentence that the
    /// relay does not offer this way to sign in.
    ///
    /// - Parameters:
    ///   - clientID: `String`, from the relay (`AuthConfig.googleClientId`).
    ///   - nonce: `String`, the relay's, as received: Google only gets its hash.
    ///   - verifier: `String`, the PKCE secret of this attempt.
    ///   - state: `String`, which the redirect must bring back.
    init?(
        clientID: String, nonce: String, verifier: String = SignInSupport.randomToken(),
        state: String = SignInSupport.randomToken()
    ) {
        let name = clientID.dropLast(Self.clientIDSuffix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard clientID.hasSuffix(Self.clientIDSuffix), name.count == 2,
            !name[0].isEmpty, name[0].allSatisfy({ $0.isASCII && $0.isNumber }),
            !name[1].isEmpty, name[1].allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLowercase) })
        else { return nil }
        let query = formEncoded([
            ("client_id", clientID), ("redirect_uri", Self.redirectURI(for: clientID)), ("response_type", "code"),
            ("scope", "openid email profile"), ("code_challenge", SignInSupport.pkceChallenge(for: verifier)),
            ("code_challenge_method", "S256"), ("state", state), ("nonce", SignInSupport.nonceHash(nonce)),
        ])
        guard let url = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?" + query) else { return nil }
        self.clientID = clientID
        self.nonce = nonce
        self.verifier = verifier
        self.state = state
        authorizationURL = url
    }

    /// The reversed client id: the URL scheme Google redirects to, and the one the sheet waits for.
    ///
    /// `signInWithGoogle` hands it to the web sheet together with the address of the page. The sheet closes by itself
    /// when Google leads to an address that begins with it, and `reply` reads that address.
    var callbackScheme: String {
        String(redirectURI.prefix { $0 != ":" })
    }

    /// Where Google sends the sheet when the user is done.
    ///
    /// `reply` compares the address that came back with it, and `tokenRequest` names it to Google a second time.
    /// `callbackScheme` is its first part.
    var redirectURI: String {
        Self.redirectURI(for: clientID)
    }

    /// Writes the redirect address of an iOS client id: the id reversed, as a URL scheme.
    ///
    /// `init` needs the address before the value is complete, so this belongs to the type and is given the id.
    /// Afterwards the property of the same name calls it for `reply` and `tokenRequest`. It is made of the client id
    /// alone, which the relay has sent: the app needs no setting of its own for Google.
    ///
    /// - Parameter clientID: `String`, with its `clientIDSuffix`.
    /// - Returns: `String`
    private static func redirectURI(for clientID: String) -> String {
        "com.googleusercontent.apps." + clientID.dropLast(clientIDSuffix.count) + ":/oauth2redirect"
    }

    /// Reads what the sheet came back with. A code counts only with the `state` of this attempt.
    ///
    /// `signInWithGoogle` asks it the moment the sheet has closed, before anything in the address is used. A code goes
    /// on to `tokenRequest`. A refusal means that the user said no on Google's page, and the attempt ends without a
    /// message; everything else ends it with one. The `state` is looked at first, because any web page could lead to
    /// such an address, but only the answer to this attempt knows that random text.
    ///
    /// - Parameter callback: `URL`, where the sheet ended.
    /// - Returns: `WebSignInReply`
    func reply(from callback: URL) -> WebSignInReply {
        let text = callback.absoluteString
        guard text.lowercased().hasPrefix(redirectURI.lowercased() + "?"),
            let fields = queryFields(of: text), fields["state"] == state
        else { return .invalid }
        if fields["error"] != nil { return .refused }
        guard let code = fields["code"], !code.isEmpty else { return .invalid }
        return .code(code)
    }

    /// Makes the request that exchanges the code for the ID token. It goes out through `HTTPTransport`.
    ///
    /// `signInWithGoogle` calls it once `reply` has accepted the code. The phone sends the request to Google itself, so
    /// the relay never sees the code or the verifier. Here the verifier leaves the phone for the first time, and it
    /// shows Google that the code is back with the app that asked for it. `idToken` then reads the answer.
    ///
    /// - Parameter code: `String`, the authorization code of `reply(from:)`.
    /// - Returns: `URLRequest`
    func tokenRequest(code: String) -> URLRequest {
        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(
            formEncoded([
                ("client_id", clientID), ("code", code), ("code_verifier", verifier),
                ("grant_type", "authorization_code"), ("redirect_uri", redirectURI),
            ]).utf8)
        return request
    }

    /// Reads the ID token out of Google's reply to `tokenRequest`: what the relay verifies.
    ///
    /// `signInWithGoogle` calls it when Google has answered with a 200. The phone does not judge the token and only
    /// passes it on, with `RelayClient.signInWithGoogle`. `verify_id_token` in the Python relay checks its signature,
    /// for whom it was made and the nonce. Without a token the user reads that Google did not complete the sign-in.
    ///
    /// - Parameter data: `Data`, JSON.
    /// - Returns: `String?`, nil when there is none.
    static func idToken(inTokenReply data: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (object?["id_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - The relay's own page

/// Signing in on the relay's web page, in the system web sign-in sheet: that is where a passkey works without an
/// entitlement, and where a relay with a Supabase project offers Google, Apple and email to everyone. The page is
/// opened with a PKCE challenge and a `state`, comes back as `askrelay://auth?code=…&state=…`, and the code is
/// exchanged with the verifier.
struct PageSignIn: Equatable, Sendable {
    static let callbackScheme = "askrelay"

    let verifier: String
    let state: String
    /// `<relay>/#app_challenge=<S256 of the verifier>&app_state=<state>`
    let url: URL

    /// Starts an attempt: makes the address the sheet opens, nil when `relay` gives none.
    ///
    /// `signInOnPage` makes one at the start of each attempt, and the web sheet opens its `url` next. The challenge and
    /// the `state` stand behind the #, the part of an address that a browser keeps to itself, so no server and no log
    /// sees them. On the page `boot` reads the two and takes them out of the address bar, and `openForApp` checks their
    /// form before it shows a way in. The verifier stays in this value until `RelayClient.exchange` sends it along with
    /// the code.
    ///
    /// - Parameters:
    ///   - relay: `URL`, the relay's base URL.
    ///   - verifier: `String`, the PKCE secret of this attempt.
    ///   - state: `String`, which the page must bring back.
    init?(relay: URL, verifier: String = SignInSupport.randomToken(), state: String = SignInSupport.randomToken()) {
        let fragment = formEncoded([
            ("app_challenge", SignInSupport.pkceChallenge(for: verifier)), ("app_state", state),
        ])
        guard let url = RelayAddress.page("/#" + fragment, of: relay) else { return nil }
        self.verifier = verifier
        self.state = state
        self.url = url
    }

    /// Reads the one-time code the page hands back. It counts only with the `state` of this attempt.
    ///
    /// Exchange it with `RelayClient.exchange(code:verifier:)`.
    ///
    /// `backToApp` on the page has written this address, and the system hands it to the app when the sheet closes.
    /// `RelayLink` reads it, as it reads every link of a relay. `signInOnPage` goes on to the exchange only with a
    /// code; anything else ends the attempt with a message, and the relay is not asked.
    ///
    /// - Parameter callback: `URL`, where the sheet ended.
    /// - Returns: `WebSignInReply`, never `refused`: the page has no such answer.
    func reply(from callback: URL) -> WebSignInReply {
        guard case .authCode(let code, let returned)? = RelayLink(callback), returned == state else { return .invalid }
        return .code(code)
    }
}

// MARK: - Rules

/// The relay's rules for an email, a name and a password, checked on the phone first so that a typo
/// costs no round trip. The relay stays the judge.
enum SignInRules {
    /// Why the relay would refuse a new password.
    enum PasswordProblem: Equatable, Sendable {
        case tooShort, tooLong, sameAsEmail
    }

    /// Checks an email and puts it in the form the relay stores.
    ///
    /// `signInWithEmail`, `signUp` and `resetPassword` pass what was typed through it, and `RelayLink` the email of a
    /// reset link. Only what comes back is sent to the relay. `clean_email` in the Python relay applies the same rules
    /// once more, since a request need not come from this app. An address has a single spelling after that, so it
    /// cannot have two accounts.
    ///
    /// - Parameter text: `String`, as typed.
    /// - Returns: `String?`, stripped and lower-cased. nil unless it has at most 254 characters, all printable, no
    ///   whitespace, exactly one "@" with text on both sides, a dot in the domain.
    static func email(_ text: String) -> String? {
        let email = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard email.unicodeScalars.count <= 254, isPrintable(email),
            !email.unicodeScalars.contains(where: \.properties.isWhitespace),
            parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, parts[1].contains(".")
        else { return nil }
        return email
    }

    /// Checks a name.
    ///
    /// `AppModel.signUp` and `AppModel.rename` check with it what was typed, and `RelayLink` the name of a relay in a
    /// pairing link. It counts code points, the numbered characters of Unicode, as `clean_name` in the Python relay
    /// does. Phone and relay therefore draw the line at the same place, also for a name with accents or emoji.
    ///
    /// - Parameter text: `String`, as typed, or from a link.
    /// - Returns: `String?`, stripped. nil unless it has 1 to 80 printable characters.
    static func name(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.unicodeScalars.count), isPrintable(name) else { return nil }
        return name
    }

    /// Checks a new password: 8 to 128 characters once NFKC-normalised, and not the email.
    ///
    /// Only `AppModel.problem` calls it, for a new account, a reset and a new password in Settings. An ordinary sign-in
    /// never comes here. NFKC brings a character that can be written in several ways, such as a full-width digit, into
    /// one form, and `new_password` in the Python relay does that too before it counts. The password itself leaves the
    /// phone as it was typed.
    ///
    /// - Parameters:
    ///   - password: `String`, as typed.
    ///   - email: `String?`, compared without case, as the relay compares. nil for an account without one.
    /// - Returns: `PasswordProblem?`, nil when the relay will take it.
    static func passwordProblem(_ password: String, email: String? = nil) -> PasswordProblem? {
        let normalized = password.precomposedStringWithCompatibilityMapping
        if normalized.unicodeScalars.count < 8 { return .tooShort }
        if normalized.unicodeScalars.count > 128 { return .tooLong }
        if let email, normalized.lowercased() == email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return .sameAsEmail
        }
        return nil
    }

    /// Says what Python's `str.isprintable()` says: no control, format, unassigned or private-use character, and no
    /// separator but the plain space.
    ///
    /// `email` and `name` ask it; a password may hold anything. It is written out here because both sides must agree:
    /// `clean_email` and `clean_name` in the Python relay ask Python's own `isprintable`. Most of what it refuses
    /// cannot be seen on a screen, and without it two names that look the same could still differ.
    ///
    /// - Parameter text: `String`
    /// - Returns: `Bool`
    private static func isPrintable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: false
            case .spaceSeparator: scalar == " "
            default: true
            }
        }
    }
}
