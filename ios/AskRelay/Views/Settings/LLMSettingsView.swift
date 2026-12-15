//  LLMSettingsView.swift — how the phone asks the model: the subject of the session, a custom
//  instruction, the language of the explanations. Which model answers is the relay's choice, or in
//  direct mode that of Settings, and is only shown here.

import SwiftUI

/// What the phone tells the model beside the photo, and which model that is.
struct LLMSettingsView: View {
    @Bindable var model: AppModel
    // Drafts: the model gets the text when editing ends, because a new subject costs a new session.
    @State private var subject = ""
    @State private var instruction = ""

    var body: some View {
        Form {
            if let note = model.llmNote {
                Section {
                    FormNote(text: note, kind: .warning)
                }
            }
            askSection
            modelSection
        }
        .navigationTitle("LLM settings")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            subject = model.settings.subject
            instruction = model.settings.instruction
        }
        .onDisappear { commit() }
    }

    /// The subject, the instruction and the language. An iPad or iPhone in Relay mode ignores the subject, and so does
    /// direct mode: it is grey.
    ///
    /// `body` shows it above `modelSection`. What is typed stays a draft in this screen until `commit` hands it to
    /// `AppModel`; the language is stored the moment it is chosen. The subject travels with the session, when
    /// `AppModel.ensureSession` opens one. The instruction and the language travel with each question, in the note that
    /// `AppSettings.note` writes.
    private var askSection: some View {
        Section {
            TextField("Subject", text: $subject)
                .submitLabel(.done)
                .onSubmit { commit() }
                .disabled(!model.usesSubject)
            TextField("Custom instruction", text: $instruction, axis: .vertical)
                .lineLimit(4)
                .onSubmit { commit() }
            Picker("Language of the explanations", selection: $model.settings.explanationLanguage) {
                ForEach(ExplanationLanguage.allCases, id: \.self) { language in
                    Text(language.label).tag(language)
                }
            }
        } header: {
            Text("How to ask")
        } footer: {
            Text(
                "Subject: what the session is about, for example “Organic chemistry”. Instruction: a sentence added to every question. Used from your next question. Changing the subject starts a new session."
            )
        }
    }

    /// The relay's provider, and its model for each time limit.
    ///
    /// `body` draws it under `askSection`. The names came with the session: `AppModel.ensureSession` copied them from
    /// the relay's answer, so every row says "not known yet" until a first session has been opened with this relay.
    /// Nothing in it can be tapped, because the model is chosen elsewhere, and the footer, `AppModel.modelChoiceNote`,
    /// says where: on the relay, or under Direct mode in Settings.
    private var modelSection: some View {
        Section {
            LabeledContent("Provider", value: model.provider ?? "not known yet")
            ForEach(model.deadlines, id: \.self) { seconds in
                LabeledContent("\(seconds) s", value: model.profiles[String(seconds)] ?? "not known yet")
            }
        } header: {
            Text("Model (read only)")
        } footer: {
            Text(model.modelChoiceNote)
        }
    }

    /// Hands the drafts to the model. An unchanged subject costs nothing; a new one starts a new session at the next
    /// question.
    ///
    /// It runs when the user finishes a field on the keyboard, and once more when the screen is left, so that nothing
    /// typed is lost. `AppModel.setSubject` forgets the open session when the subject is a new one, and
    /// `AppModel.ensureSession` then opens another, at the next question or when the Answer tab comes back. That is why
    /// the subject is not handed over letter by letter. The fields are filled again afterwards and show what was really
    /// stored.
    private func commit() {
        model.setSubject(subject)
        model.setInstruction(instruction)
        subject = model.settings.subject  // as stored: trimmed, cut to the relay's limit
        instruction = model.settings.instruction
    }
}
