//  RoundButtonStyle.swift — the look of the four buttons under the camera.

import SwiftUI

/// The four buttons under the camera: a symbol in a circle, all of one size. VoiceOver reads the title.
struct RoundButtonStyle: ButtonStyle {
    /// Filled while it can be tapped: the photo, then the check mark.
    var isNextStep = false
    @Environment(\.isEnabled) private var isEnabled

    /// Draws the button.
    ///
    /// SwiftUI calls it for every button in `AnswerControls.buttonRow`, and again when a finger touches one or when it
    /// turns grey. It keeps the symbol and hides the title, which VoiceOver, the screen reader of iOS, still reads. The
    /// colours come from `buttonFace`, as they do for the buttons with words in `SheetButtonStyle`, so that both kinds
    /// look like one family.
    ///
    /// - Parameter configuration: `Configuration`, the title and whether a finger is on it.
    /// - Returns: `some View`.
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.title2)
            .frame(width: 56, height: 56)
            .buttonFace(configuration, in: Circle(), isNextStep: isNextStep, isEnabled: isEnabled)
    }
}
