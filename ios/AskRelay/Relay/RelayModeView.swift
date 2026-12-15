//  RelayModeView.swift — this device as the relay: status, pairing QR, model settings, live log.

import SwiftUI

/// The screen of a device that is the relay. The relay starts with it and runs until it is stopped here.
struct RelayModeView: View {
    @Bindable var model: AppModel
    @State private var host = RelayHost()

    var body: some View {
        NavigationStack {
            Form {
                statusSection
                pairingSection
                ModelSection(model: $host.model)
                logSection
                stopSection
            }
            .navigationTitle("Relay mode")
        }
        .task { host.start() }
        .onChange(of: host.model) { host.applySettings() }
    }

    /// Whether the server listens, and where.
    ///
    /// `body` puts it at the top. Both values come from `RelayHost`: the state changes when the listener reports
    /// something new, and the address appears once `RelayHost.start` has found it. SwiftUI notices each change and
    /// draws the section again.
    private var statusSection: some View {
        Section {
            LabeledContent("Relay", value: host.state)
            LabeledContent("Address", value: host.publicURL ?? "no Wi-Fi address")
        } header: {
            Text("Status")
        } footer: {
            Text(
                "Keep this app open and on screen: iPadOS pauses it in the background. History stays on this device. Search and the practice page need the Mac relay."
            )
        }
    }

    /// The QR code a phone scans, or what is missing for one.
    ///
    /// The code appears by itself once `RelayHost.start` has found a Wi-Fi address, because `RelayHost.pairingLink` has
    /// a value from then on. `QRCode.image` draws it. On the phone that scans it, `AppModel.handle` takes over with the
    /// link.
    private var pairingSection: some View {
        Section("Pair a phone") {
            if let link = host.pairingLink, let code = QRCode.image(for: link) {
                Image(uiImage: code)
                    .interpolation(.none).resizable().scaledToFit()
                    // White in the dark too: a camera needs it.
                    .padding(Theme.Space.s)
                    .background(.white, in: .rect(cornerRadius: Theme.Radius.control))
                    .frame(maxWidth: 280).frame(maxWidth: .infinity)
                    .accessibilityLabel("Pairing QR code")
                Text("Scan this with the iPhone Camera app, then open it in AskRelay.")
                    .font(.subheadline).foregroundStyle(Theme.soft)
            } else {
                Text("Join a Wi-Fi network to show the pairing code.").foregroundStyle(Theme.soft)
            }
        }
    }

    /// The last 30 asks, newest first.
    ///
    /// The lines were written by `RelayCore.ask` and came here through `RelayHost.append`. An ask that still runs is
    /// missing, and so is one that was only replayed. No line shows a question or an answer.
    private var logSection: some View {
        Section("Recent asks") {
            if host.log.isEmpty {
                Text("Nothing yet.").foregroundStyle(Theme.soft)
            }
            ForEach(host.log.prefix(30), id: \.self) { line in
                Text(line).font(.footnote.monospacedDigit())
            }
        }
    }

    /// The way back to the scanner.
    ///
    /// The order counts. `RelayHost.stop` closes the server first, then the new role changes `AppModel.route`, and
    /// `RootView` puts a screen of the scanner in place of this one. `AppModel` also stores the role, so the app opens
    /// as a scanner the next time.
    private var stopSection: some View {
        Section {
            Button("Stop the relay and scan instead", role: .destructive) {
                host.stop()
                model.role = .scanner
            }
        }
    }
}
