//  SideBySide.swift — two sheet buttons that belong together.

import SwiftUI

/// Two buttons with words on them in one row when both labels fit, else stacked (large text): no label is ever cut.
struct SideBySide<Buttons: View>: View {
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.m) { buttons() }
            VStack(spacing: Theme.Space.s) { buttons() }
        }
        .buttonStyle(SheetButtonStyle())
    }
}
