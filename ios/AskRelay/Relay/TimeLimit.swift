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
    /// `RelayCore.ask` calls this as soon as it has split the form, with the field as it came and the moment the whole
    /// request was there. Without a result the phone gets a 422 and no event at all. The app only offers the limits it
    /// was told by `RelayCore.createSession`. The Rust relay checks the same field in `Form.check`, the Python relay in
    /// `create_ask`.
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
    ///
    /// The watcher in `RelayCore.run` sleeps until this moment, in a task beside the model call. `end` is counted from
    /// it.
    var deadline: ContinuousClock.Instant {
        start + .seconds(seconds)
    }

    /// When the model call is cut.
    ///
    /// A task in `RelayCore.run` sleeps until this moment and cancels the model call if it still runs. The phone waits
    /// a little longer before it gives up by itself: `RelayClient.ask` allows 45 seconds after the limit.
    var end: ContinuousClock.Instant {
        deadline + .seconds(Self.grace)
    }

    /// The milliseconds since the request was in.
    ///
    /// `RelayCore.run` reads this when the model call is about to start, when the answers are there, and when the call
    /// has ended. The numbers go to the phone with the events. From the time to the answer the card works out how much
    /// of the wait was the model's and how much was everything else.
    var elapsedMs: Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }

    /// Says whether an answer came after the limit.
    ///
    /// `RelayCore.run` asks this when the answer goes out, for the mark `late` in the event, and again at the end, to
    /// call the ask `answered` or `late`. Both times it is asked about the same number, so the two agree. The phone
    /// looks at its own clock as well, and `AskItem.apply` shows the answer as late when either of them says so.
    ///
    /// - Parameter ms: `Int`, its time, from `elapsedMs`.
    /// - Returns: `Bool`
    func isLate(_ ms: Int) -> Bool {
        ms > seconds * 1000
    }
}
