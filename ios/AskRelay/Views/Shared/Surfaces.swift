//  Surfaces.swift — what the app draws on: a card on the page, a panel at the edge of the screen, a plate over the
//  picture, a hairline.
//  Forms and lists keep the system's page and rows: a row of our own colour loses the highlight that answers a tap.

import SwiftUI

extension View {
    /// Draws the view on a sheet as wide as the screen allows. What is inside keeps its own distance to the edge:
    /// the margin line of a question runs to the very end of the sheet.
    ///
    /// `AskCard` lies on such a sheet, and so do the field of `TryAgainSheet` and the words about camera access that is
    /// off, in `AnswerView`. Forms and lists do not use it: there iOS draws the rows itself.
    ///
    /// - Returns: `some View`.
    func card() -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.sheet)
        return frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.sheet)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Theme.rule) }
    }

    /// Lays the view on a panel that runs to the edges of the screen, beside the notch too, with a hairline where the
    /// rest of the screen begins.
    ///
    /// `AnswerControls` stands on one at the bottom of the screen, with the line on its upper side. `NoticeBanner`
    /// stands on one at the top, with the line on its lower side. The line itself is a `Hairline`.
    ///
    /// - Parameter side: `Alignment`, the side of the hairline.
    /// - Returns: `some View`.
    func panel(line side: Alignment) -> some View {
        background {
            Theme.sheet.overlay(alignment: side) { Hairline() }.ignoresSafeArea()
        }
    }

    /// Puts words over the picture of answer mode on a plate of their own: readable whatever the camera sees.
    ///
    /// `RelayStatusBar` lies on one at the top of the picture, and the page number of `CameraArea` on another at the
    /// bottom. A plate has the colours of a `card` and smaller corners.
    ///
    /// - Returns: `some View`.
    func plate() -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control)
        return padding(.horizontal, Theme.Space.m).padding(.vertical, Theme.Space.s)
            .background(Theme.sheet, in: shape)
            .overlay { shape.strokeBorder(Theme.rule) }
            .padding(Theme.Space.s)
    }
}

/// A line of the ruling, one point high.
struct Hairline: View {
    var body: some View {
        Theme.rule.frame(height: 1)
    }
}
