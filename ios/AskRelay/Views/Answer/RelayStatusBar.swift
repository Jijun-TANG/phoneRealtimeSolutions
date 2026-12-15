//  RelayStatusBar.swift — over the picture of answer mode: which relay answers, and how fast.

import SwiftUI

/// The active relay's name, its dot and its round-trip time, in one line over the picture. Direct mode has a name only:
/// there is no relay to time, and how far the model is shows with the first answer.
struct RelayStatusBar: View {
    let model: AppModel

    var body: some View {
        if let relay = model.activeRelay {
            HStack(spacing: Theme.Space.s) {
                Label {
                    Text(relay.name).lineLimit(1)
                } icon: {
                    Image(systemName: Shown.symbol(ofRelay: relay.kind))
                }
                if !model.isDirect {
                    StatusDot(model: model)
                    Text(model.status.text)
                        .monospacedDigit()
                        .foregroundStyle(Theme.soft)
                        .accessibilityHidden(true)  // the dot's label says it
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.ink)
            .plate()
            .frame(maxWidth: .infinity, alignment: .leading)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // one line over the picture, at every text size
        }
    }
}
