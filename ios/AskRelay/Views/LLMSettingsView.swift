//  LLMSettingsView.swift — how the phone asks the model: the subject of the session, a custom
//  instruction, the language of the explanations. Which model answers is the relay's choice and
//  is only shown here.

import SwiftUI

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

    private var askSection: some View {
        Section {
            TextField("Subject", text: $subject)
                .submitLabel(.done)
                .onSubmit { commit() }
                .disabled(!model.usesSubjectAndInstruction)
            TextField("Custom instruction", text: $instruction, axis: .vertical)
                .lineLimit(4)
                .onSubmit { commit() }
                .disabled(!model.usesSubjectAndInstruction)
            Picker("Language of the explanations", selection: $model.settings.explanationLanguage) {
                ForEach(ExplanationLanguage.allCases, id: \.self) { language in
                    Text(language.label).tag(language)
                }
            }
        } header: {
            Text("How to ask")
        } footer: {
            Text("Subject: what the session is about, for example “Organic chemistry”. Instruction: a sentence added to every question. Used from your next question. Changing the subject starts a new session.")
        }
    }

    private var modelSection: some View {
        Section {
            LabeledContent("Provider", value: model.provider ?? "not known yet")
            ForEach(model.deadlines, id: \.self) { seconds in
                LabeledContent("\(seconds) s", value: model.profiles[String(seconds)] ?? "not known yet")
            }
        } header: {
            Text("Model (read only)")
        } footer: {
            Text(modelFooter)
        }
    }

    private var modelFooter: String {
        if model.usesSubjectAndInstruction {
            "The Mac chooses the model for each time limit: PROFILE_5, PROFILE_10, PROFILE_30, PROFILE_60 in .env, "
                + "then restart both relays. On the phone you choose the time limit."
        } else {
            "The iPad relay chooses the model on its own screen. On the phone you choose the time limit."
        }
    }

    /// Hands the drafts to the model. An unchanged subject costs nothing; a new one starts a new
    /// session at the next question.
    private func commit() {
        model.setSubject(subject)
        model.setInstruction(instruction)
        subject = model.settings.subject  // as stored: trimmed, cut to the relay's limit
        instruction = model.settings.instruction
    }
}
