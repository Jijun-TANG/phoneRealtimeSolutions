//  Shown.swift — how the screens write a date, a duration, a number of things, and draw a kind of relay.

import Foundation

/// How the screens write a date, a duration, a number of things, and draw a kind of relay.
enum Shown {
    /// Writes a date with its time, short, in the phone's language.
    ///
    /// - Parameter date: `WireDate`.
    /// - Returns: `String`.
    static func date(_ date: WireDate) -> String {
        date.date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Writes a duration in seconds with one decimal: 3240 → "3.2 s".
    ///
    /// - Parameter ms: `Double`.
    /// - Returns: `String`.
    static func seconds(ms: Double) -> String {
        String(format: "%.1f s", ms / 1000)
    }

    /// Writes a number of things: (1, "question") → "1 question"; (3, "question") → "3 questions".
    ///
    /// - Parameters:
    ///   - number: `Int`.
    ///   - noun: `String`, in the singular.
    /// - Returns: `String`.
    static func count(_ number: Int, _ noun: String) -> String {
        number == 1 ? "1 \(noun)" : "\(number) \(noun)s"
    }

    /// Names the symbol of the device a relay runs on.
    ///
    /// - Parameter kind: `String`, "mac", "ipad" or "iphone", as the relay says it.
    /// - Returns: `String`, the name of an SF Symbol.
    static func symbol(ofRelay kind: String) -> String {
        switch kind {
        case "ipad": "ipad"
        case "iphone": "iphone"
        default: "desktopcomputer"
        }
    }
}
