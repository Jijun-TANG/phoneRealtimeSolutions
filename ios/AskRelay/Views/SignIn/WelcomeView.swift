//  WelcomeView.swift — first launch, no relay yet: type the relay's address, or pair with its QR
//  code, or make this device a relay.

import SwiftUI

/// The first screen, as long as no relay is saved.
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
                RelayModeSection(model: model)
            }
            .navigationTitle("AskRelay")
            .scrollDismissesKeyboard(.interactively)
        }
    }

    /// What the app does, on the page itself: there is nothing to fill in or tap.
    private var introSection: some View {
        Section {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text(
                    "Photograph a question. Your relay asks the model and the answer comes back on this iPhone within the time limit you choose."
                )
                .font(.title3).foregroundStyle(Theme.ink)
                Text("The relay is a program on your Mac (or an iPad in Relay mode). Connect to it once.")
                    .font(.subheadline).foregroundStyle(Theme.soft)
            }
            .listRowBackground(Color.clear)
        }
    }

    /// The first way in: the relay's address, typed.
    private var addressSection: some View {
        Section {
            RelayAddressForm(model: model, address: $address)
        } header: {
            Text("Sign in to your relay")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text("The Mac's name followed by .local, its numeric address, or a full https:// address.")
                Text(Self.localNetworkSentence)
            }
        }
    }

    /// The other way in, with nothing to type. Words only: iOS's Camera app reads the code, not this one.
    private var qrSection: some View {
        Section {
            Text("1. On the Mac open http://localhost:8000 and sign in.")
            Text("2. Choose Account › Connect an iPhone.")
            Text("3. Open the iPhone's Camera app (not AskRelay) and point it at the code.")
        } header: {
            Text("Pair with a QR code")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text(
                    "A relay without accounts shows a pairing code instead: an iPad in Relay mode, or a Mac with “app.pair”. Scan it the same way."
                )
                Text(Self.localNetworkSentence)
            }
        }
    }

    private static let localNetworkSentence =
        "iOS will ask to let AskRelay find devices on your local network. Tap Allow: without it no request leaves the phone."
}
