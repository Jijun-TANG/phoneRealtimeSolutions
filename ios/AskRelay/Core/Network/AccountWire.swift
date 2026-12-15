//  AccountWire.swift — what the Mac relay sends besides the ask stream: accounts and sign-in,
//  session history, search (docs/BUILD_PLAN.md §6). Field for field, snake_case on the wire.

import Foundation

// MARK: - Accounts and sign-in

/// `GET /v1/auth/config`: what this relay lets a user sign in with.
struct AuthConfig: Codable, Equatable, Sendable {
    /// "email" and "passkey" always; "apple", "google" when the relay is set up for them; "supabase" when its page
    /// signs people in with Google, Apple or an email that a mail confirms.
    let providers: [String]
    let googleClientId: String?
    let signup: String  // "open": anyone may create an account. "invite": only with an invite code
}

/// `POST /v1/auth/challenge`: the nonce an Apple or Google sign-in is bound to.
struct AuthChallenge: Codable, Equatable, Sendable {
    let nonce: String
    let expiresIn: Int  // seconds
}

/// One passkey of an account. It is made and removed on the relay's page.
struct Passkey: Codable, Hashable, Identifiable, Sendable {
    let id: String  // the credential id, base64url
    let name: String
    let createdAt: WireDate
    let lastUsedAt: WireDate?
}

/// `GET /v1/me`: the signed-in user.
struct Account: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let email: String?  // nil for a user made by `app.pair`
    let methods: [String]  // subset of "password", "passkey", "apple", "google", "supabase", in this order
    let passkeys: [Passkey]
    let createdAt: WireDate

    /// Whether the account has a password. Then changing it, adding a passkey and deleting the account ask for the
    /// current one.
    ///
    /// `AccountView` reads it to show the form for a new password, and to ask for the current one before the account is
    /// deleted.
    var hasPassword: Bool {
        methods.contains("password")
    }

    /// Whether the account signs in on the relay's page only, with Google, Apple or a confirmed email: it has no
    /// password and no passkey on the relay itself.
    ///
    /// `AccountView` goes by it twice: it leaves out the list of passkeys, and its question before signing out names
    /// Google, Apple and the email as the way back. `noPasswordNote` chooses its sentence by it.
    var signsInOnline: Bool {
        methods == ["supabase"]
    }

    /// The ways to sign in, for the account screen: "Password, Google".
    ///
    /// `AccountView.profileSection` shows it beside the words "Sign-in methods". The list itself comes from the relay,
    /// where `account_json` puts it together from what is stored for the user.
    var methodsText: String {
        if methods.isEmpty { return "Pairing QR code" }
        return methods.map { $0 == "supabase" ? "Google, Apple or email" : $0.capitalized }.joined(separator: ", ")
    }

    /// In place of the form for a new password, on an account that has none on the relay. nil without an email: it was
    /// paired with a QR code.
    ///
    /// `AccountView.passwordSection` shows it where other accounts have their form. For an account that signs in
    /// another way it borrows the sentence of the relay's refusal `no_password`, so the app says the same in both
    /// places.
    var noPasswordNote: String? {
        if hasPassword || email == nil { return nil }
        return signsInOnline
            ? "You sign in with Google, Apple or your email. To change the password of your email, choose “Forgot password?” on the relay's page."
            : SignInError.noPassword.text
    }
}

/// What every sign-in answers, and every call that replaces the token (password change, rotate).
struct AuthResult: Codable, Equatable, Sendable {
    let token: String
    let account: Account
    let created: Bool
}

/// `POST /v1/me/app-code`: a one-time code that carries this sign-in to the relay's web page.
/// `link` and `qrSvg` come only when no PKCE challenge was sent (the code for a QR).
struct AppCode: Codable, Equatable, Sendable {
    let code: String
    let expiresIn: Int  // seconds
    let link: String?
    let qrSvg: String?
}

// MARK: - History

/// One row of `GET /v1/sessions`. `cost_usd` is left out on purpose: it is a string from one relay
/// and a number from the other, and no screen shows it.
struct SessionSummary: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let deviceLabel: String
    let subject: String?
    let startedAt: WireDate
    let endedAt: WireDate?
    let asks: Int
    let questions: Int
    let insideDeadline: Int
    let p50TtfaMs: Double?  // medians: `61.0` on the wire, null for a session without an answer
    let p50OverheadMs: Double?
}

/// One stored ask in `GET /v1/sessions/{id}`: an `AskResult` with its questions and its date.
struct PastAsk: Codable, Hashable, Identifiable, Sendable {
    let askId: UUID
    let status: String  // pending | answered | late | refused | failed
    let deadlineS: Double?
    let ttfaMs: Int?
    let totalMs: Int?
    let overheadMs: Int?
    let model: String?
    let issues: [String]
    let questions: [Question]?
    let createdAt: WireDate?  // the Mac relays send it, Relay mode does not

    /// The ask's own id, for the lists of SwiftUI.
    ///
    /// `SessionDetailView` draws one section for each ask of a session, and SwiftUI tells them apart by this. The relay
    /// has given the id, not the phone.
    var id: UUID { askId }
}

/// `GET /v1/sessions/{id}`. Relay mode answers `{"session": {"id"}, "asks": […]}` only.
struct SessionDetail: Codable, Hashable, Sendable {
    /// The session the asks belong to.
    struct Session: Codable, Hashable, Sendable {
        let id: UUID
        let deviceLabel: String?
        let subject: String?
        let locale: String?
        let startedAt: WireDate?
        let endedAt: WireDate?
    }

    let session: Session
    let asks: [PastAsk]
}

/// One row of `GET /v1/search`: a past question, nearest in meaning first.
struct SearchHit: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let kind: String
    let lang: String
    let questionText: String
    let answer: String
    let answerText: String
    let explanation: String
    let createdAt: WireDate
    let similarity: Double
}
