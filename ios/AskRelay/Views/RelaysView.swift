//  RelaysView.swift — the relays this iPhone knows: pick one, remove one, add one by its address.

import SwiftUI

struct RelaysView: View {
    @Bindable var model: AppModel
    /// Called when a relay was picked or an address sent: the sign-in screen closes the list.
    var picked: @MainActor () -> Void = {}
    @State private var address = ""

    var body: some View {
        Form {
            savedSection
            addSection
            Section {
                TroubleConnecting(address: address)
            }
        }
        .navigationTitle("Relays")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
    }

    private var savedSection: some View {
        Section {
            if model.relays.isEmpty {
                Text("No relay saved yet.").foregroundStyle(.secondary)
            }
            ForEach(model.relays) { relay in
                Button { pick(relay) } label: {
                    RelayRow(relay: relay, isActive: relay.id == model.activeRelay?.id, isSignedIn: model.hasToken(relay),
                             status: model.status.text)
                }
                .buttonStyle(.plain)  // a row, not a tinted link
                .swipeActions {
                    Button("Remove", role: .destructive) { model.remove(relay) }
                }
            }
        } header: {
            Text("Saved relays")
        } footer: {
            Text("Tap a relay to use it: one you are signed in to becomes active at once, another asks you to sign in. Swipe left to remove a relay from this iPhone.")
        }
    }

    private var addSection: some View {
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
            Text("Add a relay")
        } footer: {
            Text("The Mac's name followed by .local, its numeric address, or a full https:// address. Or scan the relay's QR code with the iPhone's Camera app: on the Mac's page choose Account › Connect an iPhone.")
        }
    }

    private var isAddressEmpty: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func pick(_ relay: RelayProfile) {
        model.select(relay)
        picked()
    }

    private func connect() {
        guard !isAddressEmpty, !model.isConnecting else { return }
        model.connect(to: address)
    }
}
