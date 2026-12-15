//  DeadlineBar.swift — how much of the time limit an answer used: the same bar as on the practice page.

import SwiftUI

/// The time limit as a bar, filled with what the answer used of it: green in time, red and full when late.
/// The words beside it say the same, so VoiceOver skips it.
struct DeadlineBar: View {
    let usedMs: Int
    let limitS: Double
    let isLate: Bool

    var body: some View {
        Theme.rule
            .overlay {
                (isLate ? Theme.margin : Theme.right).scaleEffect(x: share, anchor: .leading)
            }
            .frame(height: 8)
            .clipShape(.rect(cornerRadius: Theme.Radius.mark))
            .accessibilityHidden(true)
    }

    /// The part of the limit that was used, 0 to 1.
    ///
    /// The caller says what is late (the relay's word, or this phone's clock): the bar is then full, whatever the
    /// number beside it.
    ///
    /// `body` stretches the coloured part of the bar to this share. `AskCard` hands over the time the phone measured,
    /// `PastAskSection` the time the relay stored. It is not private like most values of a view, because `ThemeTests`
    /// checks it by numbers, without drawing a screen.
    var share: Double {
        isLate || limitS <= 0 ? 1 : min(1, Double(usedMs) / (limitS * 1000))
    }
}
