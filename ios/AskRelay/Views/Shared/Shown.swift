//  Shown.swift — how the screens write a date, a duration, a number of things, and draw a kind of relay.

import Foundation

/// How the screens write a date, a duration, a number of things, and draw a kind of relay.
enum Shown {
    /// Writes a date with its time, short, in the phone's language.
    ///
    /// The history writes every date with it, of a session, an ask or a hit of the search, and `AccountView` those of a
    /// passkey. The text of the relay has been read before that, by `WireDate`, when the reply came in. The relays
    /// write universal time, and the phone shows its own.
    ///
    /// - Parameter date: `WireDate`.
    /// - Returns: `String`.
    static func date(_ date: WireDate) -> String {
        date.date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Writes a duration in seconds with one decimal: 3240 → "3.2 s".
    ///
    /// `AskCard` writes the large time of an answer with it, `SessionRow` the median of a session, and `PastAskSection`
    /// the time of a past ask. They all go through here, so a time looks the same on the Answer tab and in the history.
    ///
    /// - Parameter ms: `Double`.
    /// - Returns: `String`.
    static func seconds(ms: Double) -> String {
        String(format: "%.1f s", ms / 1000)
    }

    /// Writes a number of things: (1, "question") → "1 question"; (3, "question") → "3 questions".
    ///
    /// Only the history needs it: `SessionRow` for its questions and photos, and `HistoryView` for the photos of the
    /// session in progress. It knows one plural, an s at the end, which is enough for these words.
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
    /// `RelayStatusBar` puts it in front of the relay's name over the camera picture, and `RelayRow` in front of each
    /// saved relay. The kind of a saved relay comes from the relay itself, through `/healthz` or its pairing link, and
    /// is stored with the relay on the phone. Direct mode has the kind of `RelayProfile.direct`, which only
    /// `RelayStatusBar` shows, as that profile is never in the list.
    ///
    /// - Parameter kind: `String`, "mac", "ipad" or "iphone", as the relay says it, or "direct" for no relay at all.
    /// - Returns: `String`, the name of an SF Symbol.
    static func symbol(ofRelay kind: String) -> String {
        switch kind {
        case "ipad": "ipad"
        case "iphone": "iphone"
        case "direct": "bolt.horizontal"
        default: "desktopcomputer"
        }
    }
}
