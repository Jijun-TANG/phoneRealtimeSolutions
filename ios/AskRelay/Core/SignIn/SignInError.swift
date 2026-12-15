//  SignInError.swift — the line under the sign-in form: why a sign-in, or a change to the account,
//  did not go through. Each case has its sentence here, in one exhaustive switch, as in Notice.swift.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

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

    /// The sentence for the user. When something has to be done on the Mac, it names the command to run there.
    ///
    /// `SignInView` shows it under the form, and in `relaySection` when the relay could not be asked what it offers.
    /// `Notice.text` puts the same sentences on the banner when a change to the account was refused.
    /// `Account.noPasswordNote` borrows one of them for the account screen.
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
        case .accountDisabled:
            "This account is disabled. On the Mac run: uv run python -m app.account enable <your email>"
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

    /// Turns the error of a failed call into the reason to show. A `SignInFailure` brings its own.
    ///
    /// `attemptSignIn` turns whatever has ended a sign-in into one of these, `loadSignInConfig` a relay that could not
    /// say what it offers, and `Notice.init` a refused change to the account. The relay's `code` decides and not its
    /// sentence, because `RelayClient.refusal` has kept the two apart. The code `code_invalid` comes from two routes,
    /// the reset of a password and the exchange after the web sheet, and only `inReset` tells which sentence fits. A
    /// code that this version of the app does not know still gives the user something to read: the relay's own words.
    ///
    /// - Parameters:
    ///   - error: `any Error`, what the call threw. A cancel is not for here: the caller has asked `isCancellation`
    ///     first.
    ///   - provider: `String`, who the user was signing in with ("Apple", "Google"), named in `inviteRequired`. Empty
    ///     for an email and a password.
    ///   - email: `String`, the account a reset was for.
    ///   - inReset: `Bool`, true when a refused code is a reset code, false when it came from the relay's page.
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
            self =
                (refusal.status ?? 0) >= 500
                ? .accountServiceDown : .relay(refusal.errorDescription ?? "The relay refused.")
            return
        }
        switch code {
        case "invalid_credentials": self = .wrongCredentials
        case "too_many_attempts": self = .tooManyAttempts(minutes: retryAfter.map { max(1, ($0 - 1) / 60 + 1) })
        case "busy": self = .busy
        case "invite_invalid": self = .inviteInvalid
        case "invite_required": self = provider.isEmpty ? .missingInviteCode : .inviteRequired(provider: provider)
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

/// A sign-in that failed on this phone's side, with its sentence already chosen.
struct SignInFailure: Error, Sendable {
    let reason: SignInError

    /// Wraps the reason, so that it can be thrown.
    ///
    /// `signInWithGoogle` and `signInOnPage` throw it when something went wrong that the relay knows nothing of, for
    /// example a web sheet that came back with a foreign `state`. It goes up to `attemptSignIn` like every other error,
    /// and `SignInError.init` takes the reason out again. An error without such a reason would only be told as
    /// something that went wrong.
    ///
    /// - Parameter reason: `SignInError`
    init(_ reason: SignInError) {
        self.reason = reason
    }
}
