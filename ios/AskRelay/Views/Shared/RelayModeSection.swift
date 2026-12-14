//  RelayModeSection.swift — the way into Relay mode, at the end of the welcome screen and of Settings.

import SwiftUI

/// A form's section that turns this device into a relay.
struct RelayModeSection: View {
    let model: AppModel

    var body: some View {
        Section {
            Button("Use this device as a relay") { model.role = .relay }
        } footer: {
            Text("Other phones can then pair with this device. Meant for an iPad that stays open on a table.")
        }
    }
}
