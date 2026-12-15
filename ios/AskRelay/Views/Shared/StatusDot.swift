//  StatusDot.swift — whether the active relay answers, as a coloured dot.

import SwiftUI

/// Green, red or grey for the active relay. The colour is doubled by a VoiceOver label here and by
/// `model.status.text` next to it on screen.
struct StatusDot: View {
    @Bindable var model: AppModel

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .accessibilityLabel(model.status.label)
    }

    /// Grey until the relay has been asked once.
    ///
    /// `body` fills the dot with it, beside the relay's name in `RelayStatusBar`. `AppModel.status` drives it:
    /// `AppModel.prepare` checks the relay when the answer screen opens, and a question that does not reach the relay
    /// turns the dot red. The next question that is answered turns it green again.
    private var color: Color {
        if model.status.isOnline { return Theme.right }
        if model.status == .offline { return Theme.margin }
        return Theme.soft
    }
}
