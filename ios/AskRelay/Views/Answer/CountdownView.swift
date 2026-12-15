//  CountdownView.swift — the seconds left to an ask that has no answer yet, in a ring.

import SwiftUI

/// The time left, as a number in a ring that empties. At zero the words change: the answer may still come.
struct CountdownView: View {
    let startedAt: Date
    let deadline: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // With Reduce Motion the number stays and the ring stops sweeping: for a number, four updates a second are
        // enough.
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : 1.0 / 30)) { context in
            ring(left: max(0, Double(deadline) - context.date.timeIntervalSince(startedAt)))
        }
    }

    /// Draws the countdown as it stands at one moment.
    ///
    /// `body` calls it up to 30 times a second with the time that is left. `AskCard.outcome` shows the countdown while
    /// a question waits for its answer, and puts the answer or the failure in its place as soon as one is there. This
    /// view only draws: when it reaches zero nothing is cancelled, the relay goes on, and a late answer can still
    /// arrive. The time runs from `AskItem.startedAt`, which is the tap, or the moment the question left the line.
    ///
    /// - Parameter left: `Double`, in seconds, 0 once the time is up.
    /// - Returns: `some View`.
    private func ring(left: Double) -> some View {
        let seconds = Int(left.rounded(.up))
        // Typed here, so that the chain below has nothing to infer.
        let fraction: CGFloat = reduceMotion ? 1 : CGFloat(left / Double(max(1, deadline)))
        return HStack(spacing: Theme.Space.l) {
            ZStack {
                Circle().stroke(Theme.rule, lineWidth: 7)
                Circle().trim(from: 0, to: fraction)
                    .stroke(left > 0 ? Theme.pen : Theme.margin, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                // The ring does not grow with the text: two digits fit in it up to this size.
                Text("\(seconds)")
                    .font(.title2.monospacedDigit().bold()).foregroundStyle(Theme.ink)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .frame(width: 64, height: 64)
            Text(left > 0 ? "Thinking…" : "Time's up. Still waiting for the answer.")
                .font(.headline).foregroundStyle(left > 0 ? Theme.ink : Theme.margin)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(left > 0 ? "Thinking" : "Time's up. Still waiting for the answer.")
        .accessibilityValue(Text("\(seconds) seconds left"))
    }
}
