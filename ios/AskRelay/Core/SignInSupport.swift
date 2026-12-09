//  SignInSupport.swift — the parts of signing in that need no screen: random values, PKCE, the
//  provider nonce, Google's OAuth requests, the relay's web sign-in page, and the relay's rules
//  for an email, a name and a password.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum SignInSupport {
    /// 32 random bytes as 43 base64url characters: a PKCE verifier, an OAuth `state`.
    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return randomToken(using: &generator)
    }

    static func randomToken(using generator: inout some RandomNumberGenerator) -> String {
        (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }.base64URL
    }

    /// PKCE S256 (RFC 7636 §4.2): base64url of the SHA-256 of the verifier.
    static func pkceChallenge(for verifier: String) -> String {
        SHA256.digest(verifier.utf8).base64URL
    }

    /// What Apple and Google get as `nonce`: lowercase hex of SHA-256 over the UTF-8 bytes of the
    /// relay's nonce, exactly as the relay sent it. The relay gets the nonce itself back with the
    /// ID token, hashes it the same way and compares with the token's `nonce` claim.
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

    /// nil unless `clientID` is an iOS client id, `<digits>-<lower-case letters and digits>.apps.googleusercontent.com`
    /// (the relay refuses to start with anything else).
    init?(clientID: String, nonce: String, verifier: String = SignInSupport.randomToken(),
          state: String = SignInSupport.randomToken()) {
        let name = clientID.dropLast(Self.clientIDSuffix.count).split(separator: "-", omittingEmptySubsequences: false)
        guard clientID.hasSuffix(Self.clientIDSuffix), name.count == 2,
              !name[0].isEmpty, name[0].allSatisfy({ $0.isASCII && $0.isNumber }),
              !name[1].isEmpty, name[1].allSatisfy({ $0.isASCII && ($0.isNumber || $0.isLowercase) }) else { return nil }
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
    var callbackScheme: String {
        String(redirectURI.prefix { $0 != ":" })
    }

    var redirectURI: String {
        Self.redirectURI(for: clientID)
    }

    private static func redirectURI(for clientID: String) -> String {
        "com.googleusercontent.apps." + clientID.dropLast(clientIDSuffix.count) + ":/oauth2redirect"
    }

    /// The authorization code in the redirect, only if it carries the `state` of this attempt.
    func reply(from callback: URL) -> WebSignInReply {
        let text = callback.absoluteString
        guard text.lowercased().hasPrefix(redirectURI.lowercased() + "?"),
              let fields = queryFields(of: text), fields["state"] == state else { return .invalid }
        if fields["error"] != nil { return .refused }
        guard let code = fields["code"], !code.isEmpty else { return .invalid }
        return .code(code)
    }

    /// The exchange of the code for the ID token, sent through `HTTPTransport`.
    func tokenRequest(code: String) -> URLRequest {
        var request = URLRequest(url: Self.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(formEncoded([
            ("client_id", clientID), ("code", code), ("code_verifier", verifier),
            ("grant_type", "authorization_code"), ("redirect_uri", redirectURI),
        ]).utf8)
        return request
    }

    /// The `id_token` of Google's reply to `tokenRequest`: what the relay verifies.
    static func idToken(inTokenReply data: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (object?["id_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - The relay's own page (passkeys)

/// Signing in on the relay's web page, in the system web sign-in sheet: that is where a passkey
/// works without an entitlement. The page is opened with a PKCE challenge and a `state`, comes back
/// as `askrelay://auth?code=…&state=…`, and the code is exchanged with the verifier.
struct PasskeySignIn: Equatable, Sendable {
    static let callbackScheme = "askrelay"

    let verifier: String
    let state: String
    /// `<relay>/#app_challenge=<S256 of the verifier>&app_state=<state>`
    let url: URL

    init?(relay: URL, verifier: String = SignInSupport.randomToken(), state: String = SignInSupport.randomToken()) {
        let fragment = formEncoded([("app_challenge", SignInSupport.pkceChallenge(for: verifier)), ("app_state", state)])
        guard let url = Self.page(relay, fragment: fragment) else { return nil }
        self.verifier = verifier
        self.state = state
        self.url = url
    }

    /// The one-time code the page hands back, only if it carries the `state` of this attempt.
    /// Exchange it with `RelayClient.exchange(code:verifier:)`.
    func reply(from callback: URL) -> WebSignInReply {
        guard case .authCode(let code, let returned)? = RelayLink(callback), returned == state else { return .invalid }
        return .code(code)
    }

    /// The relay's page already signed in, to add or remove passkeys: `<relay>/#code=<code>&return=app`,
    /// with a code from `RelayClient.appCode()`. It comes back as `askrelay://auth?done=1`.
    static func accountPage(relay: URL, code: String) -> URL? {
        page(relay, fragment: formEncoded([("code", code), ("return", "app")]))
    }

    private static func page(_ relay: URL, fragment: String) -> URL? {
        var base = relay.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/#" + fragment)
    }
}

// MARK: - Rules

/// The relay's rules for an email, a name and a password, checked on the phone first so that a typo
/// costs no round trip. The relay stays the judge.
enum SignInRules {
    enum PasswordProblem: Equatable, Sendable {
        case tooShort, tooLong, sameAsEmail
    }

    /// Stripped and lower-cased, or nil: at most 254 characters, printable, no whitespace, exactly
    /// one "@" with text on both sides, a dot in the domain.
    static func email(_ text: String) -> String? {
        let email = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard email.unicodeScalars.count <= 254, isPrintable(email), !email.unicodeScalars.contains(where: \.properties.isWhitespace),
              parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, parts[1].contains(".") else { return nil }
        return email
    }

    /// Stripped, or nil: 1 to 80 printable characters.
    static func name(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.unicodeScalars.count), isPrintable(name) else { return nil }
        return name
    }

    /// nil when the relay will take it: 8 to 128 characters once NFKC-normalised, and not the
    /// email (compared without case, as the relay compares).
    static func passwordProblem(_ password: String, email: String? = nil) -> PasswordProblem? {
        let normalized = password.precomposedStringWithCompatibilityMapping
        if normalized.unicodeScalars.count < 8 { return .tooShort }
        if normalized.unicodeScalars.count > 128 { return .tooLong }
        if let email, normalized.lowercased() == email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            return .sameAsEmail
        }
        return nil
    }

    /// Python's `str.isprintable()`: no control, format, unassigned or private-use character, and
    /// no separator but the plain space.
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
