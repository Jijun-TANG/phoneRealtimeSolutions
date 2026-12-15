//  ModelSection.swift — which model this device asks by itself, and the key for it: the form's section that Relay mode
//  and direct mode share.

import SwiftUI

/// The provider, its key, and under them the model of each time limit. It only edits: whoever shows it stores the change
/// (`RelayHost.applySettings`, `DirectModeSection`).
struct ModelSection: View {
    @Binding var model: ModelSettings

    var body: some View {
        Section {
            Picker("Provider", selection: $model.llm.provider) {
                Text("Claude (Anthropic)").tag("anthropic")
                Text("OpenAI-compatible").tag("openai")
                Text("Demo answers (no model)").tag("fake")
            }
            if model.llm.provider != "fake" {
                SecureField("API key", text: $model.apiKey)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if model.llm.provider == "openai" {
                TextField("Base URL", text: $model.llm.baseURL)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Model", text: $model.llm.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Send the JSON schema", isOn: $model.llm.useSchema)
            }
            if model.llm.provider == "anthropic" {
                TextField("One model for every deadline (optional)", text: $model.llm.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
        } header: {
            Text("Model")
        } footer: {
            Text(profileSummary)
        }
    }

    /// Which model answers each time limit: what `DeadlineProfile.resolve` will choose when an ask comes.
    ///
    /// `body` puts it in the footer of the section, in Relay mode and in direct mode alike, and it changes as soon as
    /// the provider or the model does. `RelayCore.createSession` calls the same `DeadlineProfile.resolve`, so a session
    /// opened with these settings gives the phone the same names.
    private var profileSummary: String {
        TimeLimit.offered.map { "\($0) s: \(DeadlineProfile.resolve(deadline: $0, settings: model.llm).text)" }
            .joined(separator: "   ")
    }
}
