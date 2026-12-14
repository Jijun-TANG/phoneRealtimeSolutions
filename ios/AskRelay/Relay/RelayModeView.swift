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
                modelSection
                logSection
                stopSection
            }
            .navigationTitle("Relay mode")
        }
        .task { host.start() }
        .onChange(of: host.settings) { host.applySettings() }
        .onChange(of: host.apiKey) { host.applySettings() }
    }

    /// Whether the server listens, and where.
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

    /// Which model answers, and the key for it.
    private var modelSection: some View {
        Section {
            Picker("Provider", selection: $host.settings.provider) {
                Text("Claude (Anthropic)").tag("anthropic")
                Text("OpenAI-compatible").tag("openai")
                Text("Demo answers (no model)").tag("fake")
            }
            if host.settings.provider != "fake" {
                SecureField("API key", text: $host.apiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if host.settings.provider == "openai" {
                TextField("Base URL", text: $host.settings.baseURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Model", text: $host.settings.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Send the JSON schema", isOn: $host.settings.useSchema)
            }
            if host.settings.provider == "anthropic" {
                TextField("One model for every deadline (optional)", text: $host.settings.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        } header: {
            Text("Model")
        } footer: {
            Text(profileSummary)
        }
    }

    /// The last 30 asks, newest first.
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
    private var stopSection: some View {
        Section {
            Button("Stop the relay and scan instead", role: .destructive) {
                host.stop()
                model.role = .scanner
            }
        }
    }

    /// Which model answers each time limit, under the settings.
    private var profileSummary: String {
        TimeLimit.offered.map { "\($0) s: \(DeadlineProfile.resolve(deadline: $0, settings: host.settings).text)" }
            .joined(separator: "   ")
    }
}
