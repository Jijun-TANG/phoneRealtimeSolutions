//  DirectModeSection.swift — the switch of direct mode in Settings, and with it on, the model this device asks.

import SwiftUI

/// Turns direct mode on or off. With it on, `ModelSection` follows: there is no relay to choose the model then.
struct DirectModeSection: View {
    let model: AppModel
    /// A copy to edit. Every change is stored at once, and the engine reads it there before the next question.
    @State private var settings = ModelSettings.load()

    var body: some View {
        Section {
            Toggle("Ask the model without a relay", isOn: isDirect)
        } header: {
            Text("Direct mode")
        } footer: {
            Text(
                "Your questions go from this device straight to the model, with your own API key. The key stays in the Keychain of this device. Past questions are not kept, and search and the practice page need the Mac relay."
            )
        }
        if model.isDirect {
            ModelSection(model: $settings)
                .onChange(of: settings) { store() }
        }
    }

    /// The switch. It goes through `answerDirectly`, which ends one session and opens the other, and not straight to
    /// `model.isDirect`.
    private var isDirect: Binding<Bool> {
        Binding(get: { @MainActor in model.isDirect }, set: { @MainActor on in model.answerDirectly(on) })
    }

    /// Keeps a change, then has the model forget its session, whose list of models is out of date.
    ///
    /// Called at every key typed. `DirectTransport` reads what `ModelSettings.save` stored here at its next request.
    private func store() {
        settings.save()
        model.modelSettingsChanged()
    }
}
