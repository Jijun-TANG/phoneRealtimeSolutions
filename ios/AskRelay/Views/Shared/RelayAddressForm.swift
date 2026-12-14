//  RelayAddressForm.swift — typing a relay's address: the same two rows on the welcome screen and in
//  the list of relays.

import SwiftUI

/// The field for a relay's address and Continue: two rows for a form's section.
struct RelayAddressForm: View {
    let model: AppModel
    /// Kept by the screen: its "Trouble connecting?" tests the same address.
    @Binding var address: String

    var body: some View {
        addressField
        Button {
            connect()
        } label: {
            HStack {
                Text("Continue")
                Spacer(minLength: 0)
                if model.isConnecting { ProgressView() }
            }
        }
        .disabled(isAddressEmpty || model.isConnecting)
    }

    /// The address, left as it is typed: iOS would otherwise capitalise and autocorrect "my-mac.local".
    private var addressField: some View {
        TextField("my-mac.local", text: $address)
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit { connect() }
            .accessibilityLabel("Relay address")
    }

    /// Nothing typed yet, or only spaces.
    private var isAddressEmpty: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Hands the address to the model. Go on the keyboard comes here too, even when Continue is disabled.
    private func connect() {
        guard !isAddressEmpty, !model.isConnecting else { return }
        model.connect(to: address)
    }
}
