//  AccountWire.swift — what the Mac relay sends besides the ask stream: accounts and sign-in,
//  session history, search (docs/BUILD_PLAN.md §6). Field for field, snake_case on the wire.

import Foundation

// MARK: - Dates

/// A date as the Mac relays write it: `2026-12-08T23:10:40.108624Z` (Python) or `…40.108624+00:00`
/// (Rust), with 0 to 9 fraction digits. Read here and not by a strategy of `Wire.decoder`, which
/// must keep reading the numeric dates of Relay mode's stored history.
struct WireDate: Codable, Hashable, Comparable, Sendable {
    var date: Date

    init(_ date: Date) {
        self.date = date
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let date = WireDate.parse(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a date as the relay writes them")
        }
        self.date = date
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    static func < (a: WireDate, b: WireDate) -> Bool {
        a.date < b.date
    }

    private static let secondsFrom1970To2001 = 978_307_200

    /// `YYYY-MM-DDTHH:MM:SS`, an optional `.` with 1 to 9 digits, then `Z` or `±HH:MM`. Anything
    /// else is nil. Integer arithmetic only: no formatter, no calendar, the same on every platform.
    static func parse(_ text: String) -> Date? {
        var bytes = text.utf8[...]
        func digits(_ count: Int) -> Int? {
            guard bytes.count >= count, bytes.prefix(count).allSatisfy({ (48...57).contains($0) }) else { return nil }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count).reduce(0) { $0 * 10 + Int($1) - 48 }
        }
        func skip(_ character: Unicode.Scalar) -> Bool {
            guard bytes.first == UInt8(ascii: character) else { return false }
            bytes = bytes.dropFirst()
            return true
        }
        guard let year = digits(4), skip("-"), let month = digits(2), skip("-"), let day = digits(2), skip("T"),
              let hour = digits(2), skip(":"), let minute = digits(2), skip(":"), let second = digits(2) else { return nil }
        var nanoseconds = 0
        if skip(".") {
            let count = bytes.prefix { (48...57).contains($0) }.count
            guard (1...9).contains(count), let fraction = digits(count) else { return nil }
            nanoseconds = (count..<9).reduce(fraction) { value, _ in value * 10 }
        }
        var offset = 0  // seconds east of UTC
        if !skip("Z") {
            let sign = skip("+") ? 1 : skip("-") ? -1 : 0
            guard sign != 0, let hours = digits(2), skip(":"), let minutes = digits(2), hours < 24, minutes < 60 else { return nil }
            offset = sign * (hours * 3600 + minutes * 60)
        }
        guard bytes.isEmpty, (1...12).contains(month), (1...daysIn(month: month, year: year)).contains(day),
              hour < 24, minute < 60, second < 60 else { return nil }
        let seconds = daysFrom1970(year: year, month: month, day: day) * 86400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSinceReferenceDate: Double(seconds - secondsFrom1970To2001) + Double(nanoseconds) / 1_000_000_000)
    }

    /// The same instant as the Python relay writes it: UTC, microseconds, `Z`. `parse` reads it back.
    var text: String {
        // Clamped (to the years 36…9923) so the arithmetic cannot overflow and the year keeps four digits.
        let micros = Int(max(-6.2e16, min(2.5e17, (date.timeIntervalSinceReferenceDate * 1_000_000).rounded())))
            + WireDate.secondsFrom1970To2001 * 1_000_000
        let seconds = micros.floorDivided(by: 1_000_000), fraction = micros - seconds * 1_000_000
        let days = seconds.floorDivided(by: 86400), inDay = seconds - days * 86400
        let (year, month, day) = WireDate.civil(daysFrom1970: days)
        func padded(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))T\(padded(inDay / 3600, 2)):\(padded(inDay / 60 % 60, 2))"
            + ":\(padded(inDay % 60, 2)).\(padded(fraction, 6))Z"
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    // The two conversions below are Howard Hinnant's `days_from_civil` and `civil_from_days`
    // (proleptic Gregorian calendar, day 0 = 1970-01-01).
    private static func daysFrom1970(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = y.floorDivided(by: 400), yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    private static func civil(daysFrom1970: Int) -> (year: Int, month: Int, day: Int) {
        let z = daysFrom1970 + 719_468
        let era = z.floorDivided(by: 146_097), dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153  // month counted from March
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * shifted + 2) / 5 + 1)
    }
}

private extension Int {
    /// Division rounded toward negative infinity (Swift's `/` rounds toward zero).
    func floorDivided(by divisor: Int) -> Int {
        let quotient = self / divisor
        return self % divisor < 0 ? quotient - 1 : quotient
    }
}

// MARK: - Accounts and sign-in

/// `GET /v1/auth/config`: what this relay lets a user sign in with.
struct AuthConfig: Codable, Equatable, Sendable {
    let providers: [String]  // "email" and "passkey" always; "apple", "google" when the relay is set up for them
    let googleClientId: String?
    let signup: String  // "invite": creating an account needs an invite code
}

/// `POST /v1/auth/challenge`: the nonce an Apple or Google sign-in is bound to.
struct AuthChallenge: Codable, Equatable, Sendable {
    let nonce: String
    let expiresIn: Int  // seconds
}

struct Passkey: Codable, Hashable, Identifiable, Sendable {
    let id: String  // the credential id, base64url
    let name: String
    let createdAt: WireDate
    let lastUsedAt: WireDate?
}

struct Account: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let email: String?  // nil for a user made by `app.pair`
    let methods: [String]  // subset of "password", "passkey", "apple", "google", in this order
    let passkeys: [Passkey]
    let createdAt: WireDate

    /// Changing the password, adding a passkey and deleting the account ask for the current password.
    var hasPassword: Bool {
        methods.contains("password")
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

    var id: UUID { askId }
}

/// `GET /v1/sessions/{id}`. Relay mode answers `{"session": {"id"}, "asks": […]}` only.
struct SessionDetail: Codable, Hashable, Sendable {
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
