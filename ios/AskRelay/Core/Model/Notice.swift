//  Notice.swift — the banner: what the app says when something needs the user's attention. Each case
//  has its sentence here, in one exhaustive switch: a screen shows `Text(notice.text)` and never
//  switches itself. The line under the sign-in form is `SignInError`.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Something the user must know now. One at a time, shown as a banner until the next action.
enum Notice: Equatable, Sendable {
    /// Why a relay could not be reached, by what the system reported.
    enum Reason: Equatable, Sendable {
        case noRoute  // nothing left the phone, or nothing came back: the local-network alert, no Wi-Fi
        case nameNotFound
        case noAnswer  // refused or timed out
        case needsHTTPS  // App Transport Security: plain http to a name that is not local
        case insecure  // TLS failed
        case thisPhone  // "localhost" typed on the phone
    }

    case unreachable(relay: URL, reason: Reason)
    /// `/healthz` answered, but not as a relay does.
    case notARelay(host: String)
    /// The relay is there (the Rust front door) and its account routes are not (the Python relay).
    case accountServiceDown
    case invalidAddress
    case invalidLink
    /// The one-time code of a QR was refused, or waited more than two minutes.
    case codeExpired
    /// The relay no longer accepts this phone's token.
    case signedOut(relay: String)
    /// A 401, and the relay could not say whether the token is still good.
    case signInUnconfirmed
    /// A 401 twice although the token is good.
    case stillRefused
    case noRelay
    case offline
    /// History and search live in the Python relay.
    case historyNeedsPython
    /// An iPad relay and direct mode have no search.
    case searchNeedsMac
    case capture(CaptureFlow.Problem)
    /// A change to the account was refused.
    case refused(SignInError)
    /// Anything else: the relay's own sentence.
    case relay(String)

    /// The sentence of the banner.
    ///
    /// `NoticeBanner` shows it, and `RootView` has VoiceOver read it whenever the notice changes. When an ask was
    /// refused with a 401, `AppModel.run` copies it onto the card of that question, so that the card and the banner say
    /// the same. The History tab writes it into its lists.
    var text: String {
        switch self {
        case .unreachable(let relay, let reason): Self.unreachableText(relay, reason)
        case .notARelay(let host): "\(host) answered, but not as an AskRelay relay. Check the address and the port."
        case .accountServiceDown: "This relay answered, but its account service is not running. Try again in a moment."
        case .invalidAddress:
            "This is not an address AskRelay can use. Type the Mac's name followed by .local, its numeric address, or a full https:// address."
        case .invalidLink: "This link is not valid."
        case .codeExpired:
            "This code has expired or was already used. On the Mac's page choose Connect an iPhone again and scan the new code."
        case .signedOut(let relay):
            "You were signed out of \(relay) (the password was changed, or other devices were signed out). Sign in again."
        case .signInUnconfirmed: "The relay could not confirm your sign-in. Try again in a moment."
        case .stillRefused: "The relay refused this request although you are signed in. Try again in a moment."
        case .noRelay: "No relay is paired."
        case .offline: "The relay doesn't answer. Check that it runs and that both devices share a network."
        case .historyNeedsPython:
            "History and search need the Mac's second program (the Python relay), which is not running. Answers still work."
        case .searchNeedsMac: "Search needs the Mac relay."
        case .capture(let problem):
            switch problem {
            case .noFrame: "The camera has no picture yet. Try again."
            case .unreadablePhoto: "That photo could not be read."
            case .pageLimit: "A question can have \(CaptureFlow.maxPages) pages at most."
            }
        case .refused(let error): error.text
        case .relay(let sentence): sentence
        }
    }

    /// A second paragraph under `text`: how to tell a permission problem from a network problem.
    ///
    /// `NoticeBanner` writes it in small letters under `text`. It needs `testURL` as well as `offersSettings`, so it
    /// only appears for a relay on the local network that could not be reached.
    var help: String? {
        guard let url = testURL, offersSettings else { return nil }
        return
            "Test: open \(url.absoluteString) in Safari on this iPhone. If Safari shows it and AskRelay still can't connect, "
            + "turn on Settings › Privacy & Security › Local Network › AskRelay."
    }

    /// The relay's `/healthz`, for "Test in Safari" (Safari needs no local-network permission).
    ///
    /// `NoticeBanner` offers it as Test in Safari, and `help` writes the address out. The relay then answers in the
    /// browser with the same `healthz` that `RelayClient.health` asks for.
    var testURL: URL? {
        guard case .unreachable(let relay, let reason) = self, reason != .thisPhone, reason != .needsHTTPS else {
            return nil
        }
        return RelayAddress.page("/healthz", of: relay)
    }

    /// Whether "Open Settings" helps: only iOS's local-network switch can be behind this failure.
    ///
    /// `NoticeBanner` goes by it to show the way to iOS's Settings, and `help` to explain the switch there.
    /// `RelayAddress.isLocal` knows which addresses that switch guards.
    var offersSettings: Bool {
        guard case .unreachable(let relay, let reason) = self else { return false }
        return RelayAddress.isLocal(relay) && reason != .thisPhone && reason != .needsHTTPS
    }

    /// Turns a failed call to a relay the phone is signed in to into what to say about it.
    ///
    /// `AppModel.failed` uses it for the calls about the account, and `AppModel.historyNotice` for history and search.
    /// Both have already dealt with a Python relay that is not running. A refusal with a code is handed on to
    /// `SignInError`, which has a sentence for each. The first request to a new relay takes another way: `unreachable`
    /// can say much more about why it failed.
    ///
    /// - Parameter error: `any Error`, what the call threw. A cancel is not for here: the caller has asked
    ///   `isCancellation` first.
    init(_ error: any Error) {
        if error is URLError {
            self = .offline
        } else if let refusal = error as? RelayError {
            switch refusal {
            case .http(502, _): self = .historyNeedsPython
            case .http, .badResponse: self = .relay(refusal.errorDescription ?? "The relay refused.")
            case .api: self = .refused(SignInError(refusal))
            }
        } else {
            self = .relay("Something went wrong. Try again.")
        }
    }

    /// Says why the first request to a relay failed, from the system's error code.
    ///
    /// When `reach` could not get through, `AppModel.attemptContact` puts this on the banner before it tries again. The
    /// reason found here helps to decide what `NoticeBanner` offers: the way to Settings, the test in Safari, or the
    /// sentence alone. `unreachableText` turns it into words later, when the banner is drawn.
    ///
    /// - Parameters:
    ///   - relay: `URL`, the address that was tried.
    ///   - error: `URLError`
    /// - Returns: `Notice`, always `unreachable`.
    static func unreachable(_ relay: URL, _ error: URLError) -> Notice {
        let host = RelayAddress.host(of: relay) ?? ""
        let reason: Reason
        if ["localhost", "127.0.0.1", "[::1]"].contains(host) {
            reason = .thisPhone
        } else if error.code.rawValue == -1022 {
            // appTransportSecurityRequiresSecureConnection, by number: the same on every platform.
            reason = .needsHTTPS
        } else {
            switch error.code {
            case .cannotFindHost, .dnsLookupFailed: reason = .nameNotFound
            case .cannotConnectToHost, .timedOut: reason = .noAnswer
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                reason = .insecure
            default: reason = .noRoute
            }
        }
        return .unreachable(relay: relay, reason: reason)
    }

    /// Writes the sentences about a relay that was not reached: what happened, then what to try.
    ///
    /// `text` leaves this one notice to it, because the sentence depends on the address as well as on the reason.
    /// `unreachable` has put the two together before. `RelayAddress.host` gives the name the user reads, and
    /// `RelayAddress.isLocal` decides whether a hint about iOS's question belongs to it, the one that asks for
    /// permission to use the local network.
    ///
    /// - Parameters:
    ///   - relay: `URL`, the address that was tried.
    ///   - reason: `Reason`
    /// - Returns: `String`
    private static func unreachableText(_ relay: URL, _ reason: Reason) -> String {
        let host = RelayAddress.host(of: relay) ?? relay.absoluteString
        let port = relay.port ?? (relay.scheme == "https" ? 443 : 80)
        let local = RelayAddress.isLocal(relay)
        let allow = "If iOS just asked to let AskRelay find devices on your local network, tap Allow, then Retry."
        var text: String
        switch reason {
        case .thisPhone:
            return
                "localhost means this iPhone itself. Type the Mac's name followed by .local, for example my-mac.local "
                + "(on the Mac: scutil --get LocalHostName)."
        case .needsHTTPS:
            return "iOS only allows http:// for local names and numeric addresses. Use https:// for \(host)."
        case .noRoute:
            text =
                local
                ? "AskRelay can't reach \(host) yet. \(allow) Otherwise check that the relay is running on the Mac "
                    + "and that this iPhone is on the same Wi-Fi."
                : "AskRelay can't reach \(host). Check that the relay is running and that this iPhone is online."
        case .nameNotFound:
            text =
                "The name \(host) was not found on this network. Try the Mac's numeric address (on the Mac: ipconfig getifaddr en0)."
        case .noAnswer:
            text =
                "\(host) does not answer on port \(port). Is the relay running on the Mac, started with HOST=0.0.0.0?"
        case .insecure:
            text = "The secure connection to \(host) failed."
        }
        if host.hasSuffix(".ts.net") { text += " Is Tailscale connected on this iPhone?" }
        if local, reason != .noRoute { text += " " + allow }
        return text
    }
}
