//  TimeLimit.swift — the time limit of an ask on this relay: what a phone can choose, how the field is read, and the
//  clock it starts.

import Foundation

/// The time an ask has, running since its request was in: what it waited for before its model call counts too.
struct TimeLimit: Sendable {
    /// What a phone can choose, in seconds.
    static let offered = [5, 10, 30, 60]
    /// What an ask gets that names none.
    static let usual = 10
    /// What the model has after the limit, for an answer that comes late, in seconds.
    static let grace = 30

    let seconds: Int
    /// When the request was in. Every time of the ask counts from here.
    let start: ContinuousClock.Instant

    /// Reads the field `deadline_s`.
    ///
    /// The number is looked for among those offered and never converted: `Int` of "nan" or "1e400" stops the app, with
    /// every ask that runs.
    ///
    /// - Parameters:
    ///   - field: `String?`, as the phone sent it, nil when it did not.
    ///   - start: `ContinuousClock.Instant`, when the request was in.
    /// - Returns: nil for anything that is not one of the offered numbers.
    init?(field: String?, start: ContinuousClock.Instant) {
        let number = field.map { Double($0) } ?? Double(Self.usual)
        guard let seconds = Self.offered.first(where: { Double($0) == number }) else { return nil }
        self.seconds = seconds
        self.start = start
    }

    /// When the time is up: a phone without an answer is told so.
    var deadline: ContinuousClock.Instant {
        start + .seconds(seconds)
    }

    /// When the model call is cut.
    var end: ContinuousClock.Instant {
        deadline + .seconds(Self.grace)
    }

    /// The milliseconds since the request was in.
    var elapsedMs: Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    /// Says whether an answer came after the limit.
    ///
    /// - Parameter ms: `Int`, its time, from `elapsedMs`.
    /// - Returns: `Bool`
    func isLate(_ ms: Int) -> Bool {
        ms > seconds * 1000
    }
}
