//  WireDate.swift — the relays' dates: read and written by hand, the same way on every platform.

import Foundation

/// A date as the Mac relays write it: `2026-12-08T23:10:40.108624Z` (Python) or `…40.108624+00:00`
/// (Rust), with 0 to 9 fraction digits. Read here and not by a strategy of `Wire.decoder`, which
/// must keep reading the numeric dates of Relay mode's stored history.
struct WireDate: Codable, Hashable, Comparable, Sendable {
    var date: Date

    /// Wraps a date.
    ///
    /// - Parameter date: `Date`, kept as it is.
    init(_ date: Date) {
        self.date = date
    }

    /// Reads a date out of a relay's JSON.
    ///
    /// - Parameter decoder: `any Decoder`, at a JSON string.
    /// - Throws: `DecodingError` when it is no string, or not a date as the relays write them.
    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let date = WireDate.parse(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "not a date as the relay writes them")
        }
        self.date = date
    }

    /// Writes the date as `text`, which `init(from:)` reads back.
    ///
    /// - Parameter encoder: `any Encoder`, where one JSON string goes.
    /// - Throws: `EncodingError` from the encoder.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }

    /// Puts the earlier date first.
    ///
    /// - Parameters:
    ///   - a: `WireDate`
    ///   - b: `WireDate`
    /// - Returns: `Bool`, true when `a` is before `b`.
    static func < (a: WireDate, b: WireDate) -> Bool {
        a.date < b.date
    }

    private static let secondsFrom1970To2001 = 978_307_200

    /// Reads a date written `YYYY-MM-DDTHH:MM:SS`, an optional `.` with 1 to 9 digits, then `Z` or `±HH:MM`.
    ///
    /// Integer arithmetic only: no formatter, no calendar, the same on every platform.
    ///
    /// - Parameter text: `String`, what the relay sent.
    /// - Returns: `Date?`, nil for anything else, a 30 February included.
    static func parse(_ text: String) -> Date? {
        var bytes = text.utf8[...]
        /// Takes a number off the front of `bytes`.
        ///
        /// - Parameter count: `Int`, how many digits it must have.
        /// - Returns: `Int?`, nil when they are not all there: nothing is taken then.
        func digits(_ count: Int) -> Int? {
            guard bytes.count >= count, bytes.prefix(count).allSatisfy({ (48...57).contains($0) }) else { return nil }
            defer { bytes = bytes.dropFirst(count) }
            return bytes.prefix(count).reduce(0) { $0 * 10 + Int($1) - 48 }
        }
        /// Takes one character off the front of `bytes`.
        ///
        /// - Parameter character: `Unicode.Scalar`, an ASCII one.
        /// - Returns: `Bool`, false when something else is there: nothing is taken then.
        func skip(_ character: Unicode.Scalar) -> Bool {
            guard bytes.first == UInt8(ascii: character) else { return false }
            bytes = bytes.dropFirst()
            return true
        }
        guard let year = digits(4), skip("-"), let month = digits(2), skip("-"), let day = digits(2), skip("T"),
            let hour = digits(2), skip(":"), let minute = digits(2), skip(":"), let second = digits(2)
        else { return nil }
        var nanoseconds = 0
        if skip(".") {
            let count = bytes.prefix { (48...57).contains($0) }.count
            guard (1...9).contains(count), let fraction = digits(count) else { return nil }
            nanoseconds = (count..<9).reduce(fraction) { value, _ in value * 10 }
        }
        var offset = 0  // seconds east of UTC
        if !skip("Z") {
            let sign = skip("+") ? 1 : skip("-") ? -1 : 0
            guard sign != 0, let hours = digits(2), skip(":"), let minutes = digits(2), hours < 24, minutes < 60 else {
                return nil
            }
            offset = sign * (hours * 3600 + minutes * 60)
        }
        guard bytes.isEmpty, (1...12).contains(month), (1...daysIn(month: month, year: year)).contains(day),
            hour < 24, minute < 60, second < 60
        else { return nil }
        let seconds =
            daysFrom1970(year: year, month: month, day: day) * 86400 + hour * 3600 + minute * 60 + second - offset
        return Date(
            timeIntervalSinceReferenceDate: Double(seconds - secondsFrom1970To2001) + Double(nanoseconds)
                / 1_000_000_000)
    }

    /// The same instant as the Python relay writes it: UTC, microseconds, `Z`. `parse` reads it back.
    var text: String {
        // Clamped (to the years 36…9923) so the arithmetic cannot overflow and the year keeps four digits.
        let micros =
            Int(max(-6.2e16, min(2.5e17, (date.timeIntervalSinceReferenceDate * 1_000_000).rounded())))
            + WireDate.secondsFrom1970To2001 * 1_000_000
        let seconds = micros.floorDivided(by: 1_000_000)
        let fraction = micros - seconds * 1_000_000
        let days = seconds.floorDivided(by: 86400)
        let inDay = seconds - days * 86400
        let (year, month, day) = WireDate.civil(daysFrom1970: days)
        /// Writes a number with leading zeros.
        ///
        /// - Parameters:
        ///   - value: `Int`, 0 or more.
        ///   - width: `Int`, the fewest characters.
        /// - Returns: `String`
        func padded(_ value: Int, _ width: Int) -> String {
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return
            "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))T\(padded(inDay / 3600, 2)):\(padded(inDay / 60 % 60, 2))"
            + ":\(padded(inDay % 60, 2)).\(padded(fraction, 6))Z"
    }

    /// Counts the days of a month.
    ///
    /// - Parameters:
    ///   - month: `Int`, 1 to 12: the caller has checked it, another number would crash here.
    ///   - year: `Int`, which decides about February.
    /// - Returns: `Int`, 28 to 31.
    private static func daysIn(month: Int, year: Int) -> Int {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    /// Counts the days from 1970-01-01 to a date: Howard Hinnant's `days_from_civil` (proleptic Gregorian calendar).
    ///
    /// - Parameters:
    ///   - year: `Int`
    ///   - month: `Int`, 1 to 12.
    ///   - day: `Int`, from 1.
    /// - Returns: `Int`, 0 for 1970-01-01, negative before it.
    private static func daysFrom1970(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = y.floorDivided(by: 400)
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    /// Finds the date of a day: Howard Hinnant's `civil_from_days`, the way back from `daysFrom1970(year:month:day:)`.
    ///
    /// - Parameter daysFrom1970: `Int`, 0 for 1970-01-01.
    /// - Returns: `(year: Int, month: Int, day: Int)`
    private static func civil(daysFrom1970: Int) -> (year: Int, month: Int, day: Int) {
        let z = daysFrom1970 + 719_468
        let era = z.floorDivided(by: 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153  // month counted from March
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * shifted + 2) / 5 + 1)
    }
}

extension Int {
    /// Divides and rounds toward negative infinity (Swift's `/` rounds toward zero).
    ///
    /// - Parameter divisor: `Int`, more than 0.
    /// - Returns: `Int`
    fileprivate func floorDivided(by divisor: Int) -> Int {
        let quotient = self / divisor
        return self % divisor < 0 ? quotient - 1 : quotient
    }
}
