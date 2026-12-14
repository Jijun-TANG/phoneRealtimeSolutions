//  TwoLineRow.swift — a form's row of two lines: a name, and under it what tells it from the others.

import SwiftUI

/// A name with a small grey line under it.
struct TwoLineRow: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(title).foregroundStyle(Theme.ink)
            Text(detail).font(.caption).foregroundStyle(Theme.soft)
        }
    }
}
