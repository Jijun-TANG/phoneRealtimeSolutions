//  RelayAddress.swift — where a relay is: what the user typed, and the askrelay:// links a relay
//  hands out. Everything is read by hand, the same way on every platform, and nothing is half
//  accepted: a field that is missing or malformed makes the whole address or link nil.

import Foundation

/// A relay's address: read, compared, shown, built on.
enum RelayAddress {
    /// The port the Mac relay listens on: what plain `http` means when no port was typed.
    static let relayPort = 8000

    /// Reads the address the user typed: "my-mac.local", "192.168.1.20:8010", "https://mac.tailnet.ts.net/".
    ///
    /// With no scheme: `http` for an IP address, a single-label name or a `.local` name (the hosts iOS lets an app
    /// reach without TLS), `https` for every other name. `http` without a port gets `relayPort`.
    ///
    /// The text of the address field comes from `AppModel.connect`, and a nil becomes the notice about an address that
    /// cannot be used. `TroubleConnecting` reads the same text to offer the test in Safari. `parse` takes it apart,
    /// then `url` writes the address in its one spelling. A new relay that answers there is saved under that spelling.
    ///
    /// - Parameter text: `String`, as typed.
    /// - Returns: `URL?`, the relay's base URL, nil when the text is no address.
    static func typed(_ text: String) -> URL? {
        guard var parts = parse(text) else { return nil }
        let scheme = parts.scheme ?? (parts.isLocal ? "http" : "https")
        if scheme == "http", parts.port == nil { parts.port = relayPort }
        return url(scheme: scheme, parts)
    }

    /// Reads the `url` of a link made by a relay. It says `http` or `https` itself and is taken as it is: no port is
    /// guessed.
    ///
    /// `RelayLink` reads the address of the relay in a link with it. `same` uses it too, to bring two saved addresses
    /// into one spelling before it compares them. Unlike in `typed` there is nothing to guess, because a relay has
    /// written the whole address itself.
    ///
    /// - Parameter text: `String`, the field, percent-decoded.
    /// - Returns: `URL?`, the relay's base URL, nil without a scheme.
    static func linked(_ text: String) -> URL? {
        guard let parts = parse(text), let scheme = parts.scheme else { return nil }
        return url(scheme: scheme, parts)
    }

    /// The host of a base URL, for showing ("Connect to my-mac.local?").
    ///
    /// The alert about a new relay tells the user with it where the phone would connect, and the notices name a relay
    /// that was not reached. It also stands in for the name of a relay that has sent none, in `RelayLink` and in
    /// `SignInState`. When it gives nothing, most callers show the whole address instead.
    ///
    /// - Parameter url: `URL`
    /// - Returns: `String?`, in lower case, nil when it is no http or https address.
    static func host(of url: URL) -> String? {
        parse(url.absoluteString)?.host
    }

    /// Whether two base URLs reach the same relay.
    ///
    /// A relay paired by an earlier version of the app was stored as its link spelled it
    /// ("http://Johns-Mac.local:8000"): compared without case, with default ports left out.
    ///
    /// `AppModel.relay` goes through the saved relays with it, so a link or a sign-in finds the relay that is there
    /// already and adds no second one. `AppModel.remove` uses it to see whether the sign-in on screen belongs to the
    /// relay that goes. Two equal addresses are recognised at once, and only the others are read by `linked`.
    ///
    /// - Parameters:
    ///   - a: `URL`
    ///   - b: `URL`
    /// - Returns: `Bool`
    static func same(_ a: URL, _ b: URL) -> Bool {
        if a == b { return true }
        guard let first = linked(a.absoluteString), let second = linked(b.absoluteString) else { return false }
        return first == second
    }

    /// Whether iOS counts a request to this relay as local-network traffic (its alert, its switch in Settings).
    ///
    /// `AppModel.attemptContact` asks it before its second try, because only a local address can have failed while iOS
    /// was still asking the user about the local network. `Notice` asks it as well, to decide whether a hint about the
    /// switch in Settings makes sense.
    ///
    /// - Parameter url: `URL`, the relay's base URL.
    /// - Returns: `Bool`, true for plain http, an IP address, a single-label name, a `.local` name.
    static func isLocal(_ url: URL) -> Bool {
        guard let parts = parse(url.absoluteString) else { return false }
        return parts.scheme == "http" || parts.isLocal
    }

    /// Adds `.local` to a bare name: `http://my-mac:8000` → `http://my-mac.local:8000`, what a Mac's name means on a
    /// home network.
    ///
    /// When the name that was typed could not be found, `AppModel.greet` takes this address and asks once more. If a
    /// relay answers there, it is the address the app goes on with and saves.
    ///
    /// - Parameter url: `URL`, the address that was not found.
    /// - Returns: `URL?`, nil unless the host is a single-label name (and not "localhost").
    static func withLocalSuffix(_ url: URL) -> URL? {
        guard var parts = parse(url.absoluteString), let scheme = parts.scheme, parts.host != "localhost",
            !parts.host.contains("."), !parts.host.hasPrefix("[")
        else { return nil }
        parts.host += ".local"
        return self.url(scheme: scheme, parts)
    }

    /// An address on the relay. Its base URL may end in a slash, or not.
    ///
    /// Everything that opens the relay in a browser is put together here: the practice page, the test in Safari and the
    /// page where a passkey signs in. The requests of `RelayClient` do not come this way, because they add their path
    /// to the address themselves.
    ///
    /// - Parameters:
    ///   - rest: `String`, what follows the relay's address, from the slash on ("/healthz"), percent-encoded.
    ///   - relay: `URL`, the relay's base URL.
    /// - Returns: `URL?`, nil when the two together are no URL.
    static func page(_ rest: String, of relay: URL) -> URL? {
        var base = relay.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + rest)
    }

    // MARK: Reading

    /// What an address is made of.
    private struct Parts {
        var scheme: String?  // "http" | "https", nil when none was written
        var host: String  // lower case; an IPv6 address keeps its brackets
        var port: Int?
        var isLocal: Bool  // an IP address, a single-label name, a .local name
    }

    /// Takes `[scheme://]host[:port]` apart.
    ///
    /// A path, query or fragment after it is dropped (a pasted practice link ends in `#t=<token>`: it must not travel
    /// further). `user:password@` is refused.
    ///
    /// Every function here that reads an address begins with it: `typed` for what the user wrote, `linked` for a link,
    /// and `host`, `isLocal` and `withLocalSuffix` for an address the app has already. It only takes apart what is
    /// there. A missing scheme or port stays nil, and whoever called decides what that means. `url` puts the parts
    /// together again.
    ///
    /// - Parameter text: `String`, an address from anywhere: nothing about it is trusted.
    /// - Returns: `Parts?`, nil when one part is malformed, or the scheme is another than http and https.
    private static func parse(_ text: String) -> Parts? {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var scheme: String?
        if let separator = rest.range(of: "://"),
            rest[..<separator.lowerBound].allSatisfy({ $0.isASCII && $0.isLetter })
        {
            scheme = rest[..<separator.lowerBound].lowercased()
            rest = rest[separator.upperBound...]
            guard scheme == "http" || scheme == "https" else { return nil }
        }
        let authority = rest.prefix { !"/?#".contains($0) }
        guard !authority.contains("@") else { return nil }

        var host = authority
        var portText: Substring?
        if authority.hasPrefix("[") {  // an IPv6 address
            guard let close = authority.firstIndex(of: "]") else { return nil }
            host = authority[...close]
            let after = authority[authority.index(after: close)...]
            guard after.isEmpty || after.hasPrefix(":") else { return nil }
            portText = after.isEmpty ? nil : after.dropFirst()
        } else if let colon = authority.lastIndex(of: ":") {
            host = authority[..<colon]
            portText = authority[authority.index(after: colon)...]
        }
        var port: Int?
        if let portText {
            guard (1...5).contains(portText.count), portText.allSatisfy({ $0.isASCII && $0.isNumber }),
                let number = Int(portText), (1...65535).contains(number)
            else { return nil }
            port = number
        }

        let name = host.lowercased()
        if name.hasPrefix("[") {
            let address = name.dropFirst().dropLast()
            guard address.contains(":"), address.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == ":" || $0 == ".") })
            else { return nil }
            return Parts(scheme: scheme, host: name, port: port, isLocal: true)
        }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.count <= 253,
            labels.allSatisfy({ label in
                (1...63).contains(label.count)
                    && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
            })
        else { return nil }
        let isIPv4 =
            labels.count == 4
            && labels.allSatisfy { label in label.allSatisfy(\.isNumber) && Int(label).map { $0 <= 255 } == true }
        return Parts(
            scheme: scheme, host: name, port: port, isLocal: isIPv4 || labels.count == 1 || name.hasSuffix(".local"))
    }

    /// Puts a base URL together. The scheme's own port is left out, so that one address has one spelling.
    ///
    /// `typed`, `linked` and `withLocalSuffix` end with it, once `parse` has checked every part. Because the result has
    /// only one spelling, `same` can simply compare two of them.
    ///
    /// - Parameters:
    ///   - scheme: `String`, "http" or "https": it counts, not the one in `parts`.
    ///   - parts: `Parts`, for the host and the port.
    /// - Returns: `URL?`
    private static func url(scheme: String, _ parts: Parts) -> URL? {
        let isDefault = (scheme == "http" && parts.port == 80) || (scheme == "https" && parts.port == 443)
        return URL(string: "\(scheme)://\(parts.host)" + (parts.port.flatMap { isDefault ? nil : ":\($0)" } ?? ""))
    }
}

// MARK: - Links

/// A link a relay hands out, or the web sign-in sheet coming back. Never logged: most carry a secret.
enum RelayLink: Equatable, Sendable {
    /// `askrelay://pair?url=…&token=…&name=…&kind=mac|ipad|iphone`: a relay and a token for it
    /// (`app.pair` on the Mac, the QR of Relay mode).
    case pair(url: URL, token: String, name: String, kind: String)
    /// `askrelay://account?url=…&invite=<code>`: create an account with this invite code.
    case invite(url: URL, code: String)
    /// `askrelay://account?url=…&reset=<code>&email=<email>`: choose a new password.
    case reset(url: URL, code: String, email: String)
    /// `askrelay://account?url=…&code=<app code>`: sign in as the account whose page showed the QR.
    case appCode(url: URL, code: String)
    /// `askrelay://auth?code=…&state=…`: the relay's sign-in page is done (see `PageSignIn`).
    case authCode(code: String, state: String)
    /// `askrelay://auth?done=1`: the relay's page was closed. Nothing sends it today (the page that
    /// did was cut); it is read so that such a link is never mistaken for a sign-in.
    case authDone

    /// Reads a link. nil unless every field it needs is there once and well-formed: a link is all right or it is no
    /// link.
    ///
    /// `AppModel.handle` reads every link with it that opens the app, and `PageSignIn.reply` the one the web sign-in
    /// sheet comes back with. `queryFields` takes the link apart first, and then each kind of link looks for its own
    /// fields. Nothing is saved or sent here. When it gives nothing, `AppModel.handle` says so on the banner, unless
    /// the link was meant for that sheet.
    ///
    /// - Parameter url: `URL`, what opened the app, or what the web sign-in sheet came back with.
    init?(_ url: URL) {
        let text = url.absoluteString
        guard text.lowercased().hasPrefix("askrelay://"), let fields = queryFields(of: text) else { return nil }
        let kind = text.dropFirst("askrelay://".count).prefix { !"/?#".contains($0) }.lowercased()
        /// Reads a field in the alphabets of every code the relay makes: Crockford base32 with a dash, base64url.
        ///
        /// The invite, the reset, the one-time code and the two fields of the web sheet are read with it. It looks only
        /// at the form of a code. Whether the code is good is for the relay to say, when `RelayClient` sends it there.
        ///
        /// - Parameters:
        ///   - name: `String`, the field.
        ///   - lengths: `ClosedRange<Int>`, how long the code may be.
        /// - Returns: `String?`, nil when it is missing or has another length or character.
        func code(_ name: String, _ lengths: ClosedRange<Int>) -> String? {
            fields[name].flatMap { value in
                lengths.contains(value.count)
                    && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                    ? value : nil
            }
        }
        switch kind {
        case "pair":
            guard let base = fields["url"].flatMap(RelayAddress.linked), let host = RelayAddress.host(of: base),
                let token = fields["token"], (32...512).contains(token.count),
                token.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) })
            else { return nil }
            var name = host
            var relayKind = "mac"
            if let given = fields["name"] {
                guard let checked = SignInRules.name(given) else { return nil }
                name = checked
            }
            if let given = fields["kind"] {
                guard ["mac", "ipad", "iphone"].contains(given) else { return nil }
                relayKind = given
            }
            self = .pair(url: base, token: token, name: name, kind: relayKind)
        case "account":
            guard let base = fields["url"].flatMap(RelayAddress.linked),
                ["invite", "reset", "code"].filter({ fields[$0] != nil }).count == 1
            else { return nil }
            if fields["invite"] != nil, let invite = code("invite", 4...32) {
                self = .invite(url: base, code: invite)
            } else if fields["reset"] != nil, let reset = code("reset", 4...32),
                let email = fields["email"].flatMap(SignInRules.email)
            {
                self = .reset(url: base, code: reset, email: email)
            } else if fields["code"] != nil, let appCode = code("code", 16...128) {
                self = .appCode(url: base, code: appCode)
            } else {
                return nil
            }
        case "auth":
            if fields["done"] == "1", fields["code"] == nil, fields["state"] == nil {
                self = .authDone
            } else if fields["done"] == nil, let authCode = code("code", 16...128), let state = code("state", 16...128)
            {
                self = .authCode(code: authCode, state: state)
            } else {
                return nil
            }
        default:
            return nil
        }
    }

    /// The relay the link is about. The two `auth` forms name none: they answer the relay that opened the sheet.
    ///
    /// `AppModel.handle` asks for it as soon as the link has been read. With an address it looks for the saved relay,
    /// and without one it stops, because the web sheet gets its own answer directly.
    var relayURL: URL? {
        switch self {
        case .pair(let url, _, _, _), .invite(let url, _), .reset(let url, _, _), .appCode(let url, _): url
        case .authCode, .authDone: nil
        }
    }
}

// MARK: - Queries

/// Reads the `name=value` pairs after the first `?` of a URL, percent-decoded.
///
/// `RelayLink` uses it for the links that open the app, and `GoogleSignIn.reply` for the address that Google's page
/// comes back to. Both go by single fields afterwards, so a query in which one field comes twice, and could mean two
/// things, is refused here for both.
///
/// - Parameter urlText: `String`, the whole URL.
/// - Returns: `[String: String]?`, empty without a query, nil when a name is empty or comes twice, or the
///   percent-encoding is not valid: a link is all right or it is no link.
func queryFields(of urlText: String) -> [String: String]? {
    guard let mark = urlText.firstIndex(of: "?") else { return [:] }
    let query = urlText[urlText.index(after: mark)...].prefix { $0 != "#" }
    var fields: [String: String] = [:]
    for pair in query.split(separator: "&") {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let name = parts[0].removingPercentEncoding, !name.isEmpty, fields[name] == nil,
            let value = parts.count == 2 ? parts[1].removingPercentEncoding : ""
        else { return nil }
        fields[name] = value
    }
    return fields
}

/// Writes `name=value&…`, for a URL query and for a form body.
///
/// Everything but RFC 3986's unreserved characters is percent-encoded. (`URLComponents` leaves "+" alone, and a server
/// reads it as a space.)
///
/// `RelayClient.search` writes its query with it, `GoogleSignIn` the address of Google's page and the form that trades
/// in the code, and `PageSignIn` what follows the # in the address of the relay's page. `queryFields` is the way back
/// for the addresses that return.
///
/// - Parameter fields: `[(String, String)]`, names and values, written in this order.
/// - Returns: `String`
func formEncoded(_ fields: [(String, String)]) -> String {
    let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    /// Percent-encodes one name or value.
    ///
    /// `formEncoded` sends each name and each value through it before it joins them with its own signs. An ampersand or
    /// an equals sign inside a value can then no longer be taken for the end of a field.
    ///
    /// - Parameter text: `String`
    /// - Returns: `String`
    func encoded(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "" }
    return fields.map { "\(encoded($0.0))=\(encoded($0.1))" }.joined(separator: "&")
}
