//  AskRelayApp.swift — entry point. Pairing deep link, and the Scanner / Relay role switch.

import SwiftUI

@main
struct AskRelayApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .onOpenURL { model.handlePairingLink($0) }  // askrelay://pair?url=…&token=…&name=…&kind=…
        }
    }
}

struct RootView: View {
    @Bindable var model: AppModel

    var body: some View {
        switch model.role {
        case .relay:
            RelayModeView(model: model)
        case .scanner:
            if model.relays.isEmpty {
                PairingHelpView(model: model)
            } else {
                ScannerView(model: model)
            }
        }
    }
}

/// First launch: no relay yet.
struct PairingHelpView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: "qrcode.viewfinder").font(.system(size: 52)).foregroundStyle(.tint)
            Text("Pair with a relay").font(.largeTitle.bold())
            Text("AskRelay sends the question you photograph to a relay, which asks the AI model and sends the answer back.")
                .foregroundStyle(.secondary)
            Label("On the Mac, run “uv run python -m app.pair” and scan the QR code with the Camera app.",
                  systemImage: "desktopcomputer")
            Label("Or open AskRelay on an iPad, switch it to Relay mode, and scan the code it shows.",
                  systemImage: "ipad")
            if let banner = model.banner {
                Label(banner, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Spacer()
            Button("Use this device as a relay") { model.role = .relay }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .frame(maxWidth: .infinity)
        }
        .padding(28)
    }
}
