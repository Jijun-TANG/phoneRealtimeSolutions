//  FormNote.swift — a sentence with an icon, for the rows of forms and lists.

import SwiftUI

/// A sentence with an icon in front: a hint, something done, a warning, an error. The icon says what kind it is,
/// so the colour is not the only sign.
struct FormNote: View {
    /// What the sentence is. It chooses the icon and its colour.
    enum Kind { case info, done, warning, error }

    let text: String
    var kind = Kind.info

    var body: some View {
        Label {
            Text(text).font(.footnote).foregroundStyle(Theme.ink)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .accessibilityElement(children: .combine)
    }

    /// The icon of each kind, an SF Symbol.
    private var symbol: String {
        switch kind {
        case .info: "info.circle"
        case .done: "checkmark.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    /// The colour of the icon. The sentence stays in the colour of text.
    private var tint: Color {
        switch kind {
        case .info: Theme.soft
        case .done: Theme.right
        case .warning: Theme.warn
        case .error: Theme.margin
        }
    }
}
