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
    ///
    /// `body` puts it above Continue. The text belongs to the screen around the form, `WelcomeView` or `RelaysView`,
    /// where `TroubleConnecting` tests the same address. Go on the keyboard does the same as the button: both call
    /// `connect`.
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
    ///
    /// `body` turns Continue grey with it, and `connect` asks again, because the keyboard does not know about the grey
    /// button. Whether the text is an address at all is found out later, by `RelayAddress.typed`.
    private var isAddressEmpty: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Hands the address to the model. Go on the keyboard comes here too, even when Continue is disabled.
    ///
    /// Continue and `addressField` both end here. `AppModel.connect` asks the relay who it is and how one can sign in
    /// there; when it has answered, `AppModel.route` changes and the sign-in screen appears. Until then
    /// `AppModel.isConnecting` is true, `body` shows a spinner, and a second try cannot start. A relay that does not
    /// answer is reported by `NoticeBanner`, with a button to try again.
    private func connect() {
        guard !isAddressEmpty, !model.isConnecting else { return }
        model.connect(to: address)
    }
}
