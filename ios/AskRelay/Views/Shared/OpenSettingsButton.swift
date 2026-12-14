//  OpenSettingsButton.swift — the way to AskRelay's page in iOS's Settings (camera, local network).

import SwiftUI
import UIKit

/// Opens AskRelay's page in iOS's Settings. The place it stands in gives it its button style.
struct OpenSettingsButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}
