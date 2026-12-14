//  SettingsView.swift — the Settings tab: account, relay, capture (confirm before sending),
//  answers, LLM settings, Relay mode, about.

import SwiftUI

/// The Settings tab.
struct SettingsView: View {
    /// The screens one level below.
    private enum Page: Hashable { case account, relays, llm }

    @Bindable var model: AppModel
    @State private var sessionStarted = false

    var body: some View {
        Form {
            accountSection
            relaySection
            captureSection
            answersSection
            llmSection
            RelayModeSection(model: model)
            aboutSection
        }
        .navigationTitle("Settings")
        .navigationDestination(for: Page.self) { page in
            destination(page)
        }
        .task { model.refreshAccount() }
    }

    /// Opens the screen of a row.
    ///
    /// - Parameter page: `Page`.
    /// - Returns: `some View`.
    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .account: AccountView(model: model)
        case .relays: RelaysView(model: model)
        case .llm: LLMSettingsView(model: model)
        }
    }

    // MARK: Account and relay

    /// Who is signed in. The row opens the account.
    private var accountSection: some View {
        Section("Account") {
            NavigationLink(value: Page.account) {
                if let account = model.account {
                    TwoLineRow(title: account.name, detail: account.email ?? "Paired with a QR code")
                } else {
                    Text("Account and sign out")
                }
            }
        }
    }

    /// The active relay and how it answers, the way to the others, a new session, the practice page.
    private var relaySection: some View {
        Section {
            if let relay = model.activeRelay {
                TwoLineRow(title: relay.name, detail: relay.baseURL.absoluteString)
                LabeledContent("Status", value: model.status.text.isEmpty ? "not checked yet" : model.status.text)
                    .accessibilityLabel(model.status.label)
            }
            NavigationLink("Other relays, add a relay", value: Page.relays)
            Button("Start a new session") {
                model.newSession()
                sessionStarted = true
            }
            if sessionStarted {
                FormNote(text: "A new session has started.", kind: .done)
            }
            if let url = model.practicePageURL {
                Link("Open the practice page", destination: url)
            }
        } header: {
            Text("Relay")
        } footer: {
            Text(
                "A session groups your questions in History. The practice page opens in Safari, already signed in: passkeys are added and removed there."
            )
        }
    }

    // MARK: Capture and answers

    /// How a photo is taken and sent.
    private var captureSection: some View {
        Section {
            Toggle("Confirm before sending", isOn: $model.settings.confirmBeforeSending)
            Picker("Photo size", selection: $model.settings.maxLongEdge) {
                Text("1280 px (fastest)").tag(1280)
                Text("1568 px").tag(1568)
                Text("2048 px (small print)").tag(2048)
            }
            Toggle("Haptics", isOn: $model.settings.haptics)
        } header: {
            Text("Capture")
        } footer: {
            Text(
                "Confirm before sending. On: each photo waits for the check mark, Retake or Add page. Off: each photo is sent the moment it is taken, one page per question."
            )
        }
    }

    /// The time limit, and whether answers are spoken.
    private var answersSection: some View {
        Section {
            Picker("Time limit", selection: $model.settings.deadline) {
                ForEach(model.deadlines, id: \.self) { seconds in
                    Text("\(seconds) s").tag(seconds)
                }
            }
            Toggle("Speak answers", isOn: $model.settings.speakAnswers)
        } header: {
            Text("Answers")
        } footer: {
            Text("The time limit applies from your next question.")
        }
    }

    /// The way to the LLM settings.
    private var llmSection: some View {
        Section {
            NavigationLink("LLM settings", value: Page.llm)
        } footer: {
            Text(
                "The subject of the session, a custom instruction, the language of the explanations, and which model answers each time limit."
            )
        }
    }

    // MARK: About

    /// The version of the app, and the active relay with its address.
    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: Self.version)
            if let relay = model.activeRelay {
                LabeledContent("Relay", value: relay.name)
                LabeledContent("Address", value: relay.baseURL.absoluteString)
            }
        } header: {
            Text("About")
        } footer: {
            Text(
                "Installed from Xcode with a free Apple ID, the app stops opening after 7 days. Connect the iPhone to the Mac and press Run in Xcode again. The guides are in the docs folder of the project on the Mac."
            )
        }
    }

    /// "1.0 (1)": version and build, as the project sets them.
    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
