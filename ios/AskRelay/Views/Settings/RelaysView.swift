//  RelaysView.swift — the relays this iPhone knows: pick one, remove one, add one by its address.

import SwiftUI

/// The list of relays, and the form that adds one.
struct RelaysView: View {
    @Bindable var model: AppModel
    /// Called when a saved relay was picked: the sign-in screen closes the list. After a typed address that screen
    /// closes it itself, once the relay there has answered.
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

    /// The relays this iPhone knows. A tap picks one, a swipe removes it.
    ///
    /// It is the first part of `body`, above `addSection`. A tap on a row calls `pick`. A swipe calls
    /// `AppModel.remove`, which forgets the relay and its token on this phone and sends nothing to the relay. The
    /// status beside the active relay is what `AppModel` saw last; the other relays are not asked.
    private var savedSection: some View {
        Section {
            if model.relays.isEmpty {
                Text("No relay saved yet.").foregroundStyle(Theme.soft)
            }
            ForEach(model.relays) { relay in
                Button {
                    pick(relay)
                } label: {
                    RelayRow(
                        relay: relay, isActive: relay.id == model.activeRelay?.id, isSignedIn: model.hasToken(relay),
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
            Text(
                "Tap a relay to use it: one you are signed in to becomes active at once, another asks you to sign in. Swipe left to remove a relay from this iPhone."
            )
        }
    }

    /// The address of one more.
    ///
    /// `RelayAddressForm` does the work, as on the welcome screen. The text is kept here in `address`, because
    /// `TroubleConnecting` under it tests the same address. When a relay answers at that address, the sign-in screen
    /// appears by itself.
    private var addSection: some View {
        Section {
            RelayAddressForm(model: model, address: $address)
        } header: {
            Text("Add a relay")
        } footer: {
            Text(
                "The Mac's name followed by .local, its numeric address, or a full https:// address. Or scan the relay's QR code with the iPhone's Camera app: on the Mac's page choose Account › Connect an iPhone."
            )
        }
    }

    /// Makes a relay the active one and says so to the screen that opened the list.
    ///
    /// A tap on a row of `savedSection` calls it. `AppModel.select` drops what belonged to the relay before, its
    /// session, its cards and its account, and gets the new one ready in a task of its own. `picked` follows at once,
    /// without waiting for that task: it closes the list when the sign-in screen has opened it, and does nothing when
    /// Settings has. If this phone has no token for the chosen relay, the sign-in screen comes up.
    ///
    /// - Parameter relay: `RelayProfile`.
    private func pick(_ relay: RelayProfile) {
        model.select(relay)
        picked()
    }
}

/// One saved relay in a list: what it is, where it is, whether this iPhone is signed in to it.
private struct RelayRow: View {
    let relay: RelayProfile
    let isActive: Bool
    let isSignedIn: Bool
    /// "12 ms" / "offline": only known for the active relay.
    var status = ""

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: Shown.symbol(ofRelay: relay.kind))
                .frame(width: 28)
                .foregroundStyle(Theme.soft)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(relay.name).foregroundStyle(Theme.ink)
                Text(relay.baseURL.absoluteString).font(.caption).foregroundStyle(Theme.soft)
                if !isSignedIn {
                    Text("Signed out").font(.caption).foregroundStyle(Theme.soft)
                }
            }
            Spacer(minLength: 0)
            if isActive {
                Text(status).font(.caption.monospacedDigit()).foregroundStyle(Theme.soft)
                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Active")
            }
        }
        .contentShape(Rectangle())
    }
}
