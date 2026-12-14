//  SheetButtonStyle.swift — the look of the buttons that stand on a card, a panel or the notice. A button that is a
//  row of a form keeps the system's look.

import SwiftUI

/// A button with words on it, 44 points high or more.
struct SheetButtonStyle: ButtonStyle {
    /// Filled while it can be tapped: the one thing to do next.
    var isNextStep = false
    @Environment(\.isEnabled) private var isEnabled

    /// Draws the button.
    ///
    /// - Parameter configuration: `Configuration`, the title, its role and whether a finger is on it.
    /// - Returns: `some View`.
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
            .frame(minHeight: 44)
            .buttonFace(
                configuration, in: RoundedRectangle(cornerRadius: Theme.Radius.control),
                isNextStep: isNextStep, isEnabled: isEnabled)
    }
}

extension View {
    /// Gives a button the face all of ours share: filled with the pen, or outlined with words in the pen's colour.
    ///
    /// - Parameters:
    ///   - configuration: `ButtonStyleConfiguration`, its role and whether a finger is on it.
    ///   - shape: `some InsettableShape`.
    ///   - isNextStep: `Bool`, filled while it can be tapped.
    ///   - isEnabled: `Bool`, faded when false.
    /// - Returns: `some View`.
    func buttonFace(
        _ configuration: ButtonStyleConfiguration, in shape: some InsettableShape, isNextStep: Bool, isEnabled: Bool
    ) -> some View {
        let isFilled = isNextStep && isEnabled
        let words = configuration.role == .destructive ? Theme.margin : Theme.pen
        return foregroundStyle(isFilled ? Theme.onPen : isEnabled ? words : Theme.soft)
            .background(isFilled ? Theme.pen : Theme.paper, in: shape)
            .overlay { if !isFilled { shape.strokeBorder(Theme.rule) } }
            .opacity(isEnabled && !configuration.isPressed ? 1 : 0.5)
    }
}
