//  Notice.swift — what the app says when something needs the user's attention: the banner
//  (`Notice`) and the line under the sign-in form (`SignInError`). Each case has its sentence
//  here, in one exhaustive switch: a screen shows `Text(notice.text)` and never switches itself.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - The sign-in screen's error

/// Why a sign-in, or a change to the account, did not go through.
enum SignInError: Equatable, Sendable {
    // Seen on the phone, before any request.
    case invalidEmail, missingPassword, weakPassword, passwordTooLong, invalidName, missingInviteCode, missingResetCode
    // The relay's refusals, by their `code`.
    case wrongCredentials
    case tooManyAttempts(minutes: Int?)
    case busy
    case inviteInvalid
    case inviteRequired(provider: String)
    case emailInUse
    case resetCodeInvalid(email: String)
    case accountDisabled
    case wrongPassword
    case noPassword
    case providerOff
    case providerUnavailable
    case notVerified
    case pageCodeInvalid
    // This phone's side of a sign-in.
    case appleUnavailable
    case googleFailed
    case pageFailed
    case offline
    case accountServiceDown
    /// Anything else: the relay's own sentence.
    case relay(String)

    var text: String {
        switch self {
        case .invalidEmail: "This does not look like an email address."
        case .missingPassword: "Type your password."
        case .weakPassword: "Use 8 characters or more, and not your email."
        case .passwordTooLong: "Use 128 characters at most."
        case .invalidName: "Type a name of 1 to 80 characters."
        case .missingInviteCode: "Type an invite code. On the Mac run: uv run python -m app.account invite"
        case .missingResetCode: "Type the reset code. On the Mac run: uv run python -m app.account reset <your email>"
        case .wrongCredentials: "Wrong email or password."
        case .tooManyAttempts(let minutes):
            if let minutes {
                "Too many wrong attempts. Try again in \(minutes) \(minutes == 1 ? "minute" : "minutes"), or reset the password with a code from the Mac."
            } else {
                "Too many wrong attempts. Try again later, or reset the password with a code from the Mac."
            }
        case .busy: "The relay is busy. Try again in a few seconds."
        case .inviteInvalid:
            "This invite code no longer works (a code works once, for 24 hours). On the Mac run: uv run python -m app.account invite"
        case .inviteRequired(let provider):
            "This is the first sign-in for this account. Choose Create account, type an invite code, then continue with \(provider)."
        case .emailInUse: "An account with this email already exists. Sign in with its password."
        case .resetCodeInvalid(let email):
            "This reset code no longer works. On the Mac run: uv run python -m app.account reset \(email.isEmpty ? "<your email>" : email)"
        case .accountDisabled: "This account is disabled. On the Mac run: uv run python -m app.account enable <your email>"
        case .wrongPassword: "Wrong password."
        case .noPassword:
            "This account has no password yet. Set one with a reset code: on the Mac run uv run python -m app.account reset <your email>"
        case .providerOff: "This relay does not offer this way to sign in."
        case .providerUnavailable: "The relay could not check this sign-in with Apple or Google. Try again in a moment."
        case .notVerified: "The relay could not verify this sign-in. Try again."
        case .pageCodeInvalid: "The sign-in took too long. Try again."
        case .appleUnavailable:
            "Sign in with Apple could not start. An app installed with a free Apple ID cannot include Sign in with Apple. Use email, Google or the QR code."
        case .googleFailed: "Google did not complete the sign-in. Try again."
        case .pageFailed: "The sign-in page did not finish. Try again."
        case .offline: "The relay doesn't answer. Check that it runs and that both devices share a network."
        case .accountServiceDown: "This relay answered, but its account service is not running. Try again in a moment."
        case .relay(let sentence): sentence
        }
    }

    /// What a failed call becomes. `provider` names who the user was signing in with ("Google");
    /// `email` is the account a reset was for.
    init(_ error: any Error, provider: String = "Google", email: String = "", inReset: Bool = false) {
        if let failure = error as? SignInFailure {
            self = failure.reason
            return
        }
        guard let refusal = error as? RelayError else {
            self = error is URLError ? .offline : .relay("Something went wrong. Try again.")
            return
        }
        guard case .api(let status, let code, let detail, let retryAfter) = refusal else {
            // No `code`: the front door's 502 while the Python relay is down, or a relay that sent nonsense.
            self = (refusal.status ?? 0) >= 500 ? .accountServiceDown : .relay(refusal.errorDescription ?? "The relay refused.")
            return
        }
        switch code {
        case "invalid_credentials": self = .wrongCredentials
        case "too_many_attempts": self = .tooManyAttempts(minutes: retryAfter.map { max(1, ($0 + 59) / 60) })
        case "busy": self = .busy
        case "invite_invalid": self = .inviteInvalid
        case "invite_required": self = .inviteRequired(provider: provider)
        case "email_in_use": self = .emailInUse
        case "code_invalid": self = inReset ? .resetCodeInvalid(email: email) : .pageCodeInvalid
        case "account_disabled": self = .accountDisabled
        case "wrong_password": self = .wrongPassword
        case "no_password": self = .noPassword
        case "weak_password": self = .weakPassword
        case "invalid_email": self = .invalidEmail
        case "invalid_name": self = .invalidName
        case "provider_disabled": self = .providerOff
        case "provider_unavailable": self = .providerUnavailable
        case "invalid_token", "nonce_invalid": self = .notVerified
        default: self = .relay(detail.isEmpty ? "The relay answered \(status)." : detail)
        }
    }
}

// MARK: - The banner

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
    case capture(CaptureFlow.Problem)
    /// A change to the account was refused.
    case refused(SignInError)
    /// Anything else: the relay's own sentence.
    case relay(String)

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
    var help: String? {
        guard let url = testURL, offersSettings else { return nil }
        return "Test: open \(url.absoluteString) in Safari on this iPhone. If Safari shows it and AskRelay still can't connect, "
            + "turn on Settings › Privacy & Security › Local Network › AskRelay."
    }

    /// The relay's `/healthz`, for "Test in Safari" (Safari needs no local-network permission).
    var testURL: URL? {
        guard case .unreachable(let relay, let reason) = self, reason != .thisPhone, reason != .needsHTTPS else { return nil }
        return URL(string: Self.trimmed(relay) + "/healthz")
    }

    /// Whether "Open Settings" helps: only iOS's local-network switch can be behind this failure.
    var offersSettings: Bool {
        guard case .unreachable(let relay, let reason) = self else { return false }
        return RelayAddress.isLocal(relay) && reason != .thisPhone && reason != .needsHTTPS
    }

    /// What a failed call to a relay the phone is signed in to becomes.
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

    /// Why the first request to `relay` failed, from the system's error code.
    static func unreachable(_ relay: URL, _ error: URLError) -> Notice {
        let host = RelayAddress.host(of: relay) ?? ""
        let reason: Reason
        if ["localhost", "127.0.0.1", "[::1]"].contains(host) {
            reason = .thisPhone
        } else if error.code.rawValue == -1022 {  // appTransportSecurityRequiresSecureConnection, by number: the same on every platform
            reason = .needsHTTPS
        } else {
            switch error.code {
            case .cannotFindHost, .dnsLookupFailed: reason = .nameNotFound
            case .cannotConnectToHost, .timedOut: reason = .noAnswer
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid: reason = .insecure
            default: reason = .noRoute
            }
        }
        return .unreachable(relay: relay, reason: reason)
    }

    private static func unreachableText(_ relay: URL, _ reason: Reason) -> String {
        let host = RelayAddress.host(of: relay) ?? relay.absoluteString
        let port = relay.port ?? (relay.scheme == "https" ? 443 : 80)
        let local = RelayAddress.isLocal(relay)
        let allow = "If iOS just asked to let AskRelay find devices on your local network, tap Allow, then Retry."
        var text: String
        switch reason {
        case .thisPhone:
            return "localhost means this iPhone itself. Type the Mac's name followed by .local, for example my-mac.local "
                + "(on the Mac: scutil --get LocalHostName)."
        case .needsHTTPS:
            return "iOS only allows http:// for local names and numeric addresses. Use https:// for \(host)."
        case .noRoute:
            text = local
                ? "AskRelay can't reach \(host) yet. \(allow) Otherwise check that the relay is running on the Mac "
                    + "and that this iPhone is on the same Wi-Fi."
                : "AskRelay can't reach \(host). Check that the relay is running and that this iPhone is online."
        case .nameNotFound:
            text = "The name \(host) was not found on this network. Try the Mac's numeric address (on the Mac: ipconfig getifaddr en0)."
        case .noAnswer:
            text = "\(host) does not answer on port \(port). Is the relay running on the Mac, started with HOST=0.0.0.0?"
        case .insecure:
            text = "The secure connection to \(host) failed."
        }
        if host.hasSuffix(".ts.net") { text += " Is Tailscale connected on this iPhone?" }
        if local, reason != .noRoute { text += " " + allow }
        return text
    }

    private static func trimmed(_ relay: URL) -> String {
        var text = relay.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}
