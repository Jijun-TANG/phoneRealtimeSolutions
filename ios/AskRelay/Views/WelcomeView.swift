//  WelcomeView.swift — first launch, no relay yet: type the relay's address, or pair with its QR
//  code, or make this device a relay.

import SwiftUI

struct WelcomeView: View {
    @Bindable var model: AppModel
    @State private var address = ""

    var body: some View {
        NavigationStack {
            Form {
                introSection
                addressSection
                qrSection
                Section {
                    TroubleConnecting(address: address)
                }
                relayModeSection
            }
            .navigationTitle("AskRelay")
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var introSection: some View {
        Section {
            Text("Photograph a question. Your relay asks the model and the answer comes back on this iPhone within the time limit you choose.")
            Text("The relay is a program on your Mac (or an iPad in Relay mode). Connect to it once.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var addressSection: some View {
        Section {
            RelayAddressField(address: $address) { connect() }
            Button { connect() } label: {
                HStack {
                    Text("Continue")
                    Spacer(minLength: 0)
                    if model.isConnecting { ProgressView() }
                }
            }
            .disabled(isAddressEmpty || model.isConnecting)
        } header: {
            Text("Sign in to your relay")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("The Mac's name followed by .local, its numeric address, or a full https:// address.")
                Text(Self.localNetworkSentence)
            }
        }
    }

    private var qrSection: some View {
        Section {
            Text("1. On the Mac open http://localhost:8000 and sign in.")
            Text("2. Choose Account › Connect an iPhone.")
            Text("3. Open the iPhone's Camera app (not AskRelay) and point it at the code.")
        } header: {
            Text("Pair with a QR code")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("A relay without accounts shows a pairing code instead: an iPad in Relay mode, or a Mac with “app.pair”. Scan it the same way.")
                Text(Self.localNetworkSentence)
            }
        }
    }

    private var relayModeSection: some View {
        Section {
            Button("Use this device as a relay") { model.role = .relay }
        } footer: {
            Text("Other phones can then pair with this device. Meant for an iPad that stays open on a table.")
        }
    }

    private static let localNetworkSentence =
        "iOS will ask to let AskRelay find devices on your local network. Tap Allow: without it no request leaves the phone."

    private var isAddressEmpty: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func connect() {
        guard !isAddressEmpty, !model.isConnecting else { return }
        model.connect(to: address)
    }
}
