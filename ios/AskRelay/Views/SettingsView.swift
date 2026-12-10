//  SettingsView.swift — the Settings tab: account, relay, capture (confirm before sending),
//  answers, LLM settings, Relay mode, about.

import SwiftUI

struct SettingsView: View {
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
            relayModeSection
            aboutSection
        }
        .navigationTitle("Settings")
        .navigationDestination(for: Page.self) { page in
            destination(page)
        }
        .task { model.refreshAccount() }
    }

    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .account: AccountView(model: model)
        case .relays: RelaysView(model: model)
        case .llm: LLMSettingsView(model: model)
        }
    }

    // MARK: Account and relay

    private var accountSection: some View {
        Section("Account") {
            NavigationLink(value: Page.account) {
                if let account = model.account {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.name)
                        Text(account.email ?? "Paired with a QR code").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Account and sign out")
                }
            }
        }
    }

    private var relaySection: some View {
        Section {
            if let relay = model.activeRelay {
                VStack(alignment: .leading, spacing: 2) {
                    Text(relay.name)
                    Text(relay.baseURL.absoluteString).font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Status", value: model.status.text.isEmpty ? "not checked yet" : model.status.text)
                    .accessibilityLabel(model.status.label)
            }
            NavigationLink("Other relays, add a relay", value: Page.relays)
            Button("Start a new session") {
                model.newSession()
                sessionStarted = true
            }
            if sessionStarted {
                Label("A new session has started.", systemImage: "checkmark.circle").font(.footnote)
            }
            if let url = model.practicePageURL {
                Link("Open the practice page", destination: url)
            }
        } header: {
            Text("Relay")
        } footer: {
            Text("A session groups your questions in History. The practice page opens in Safari, already signed in: passkeys are added and removed there.")
        }
    }

    // MARK: Capture and answers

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
            Text("Confirm before sending. On: after each photo you choose \(model.sendLabel), Retake or Add page. Off: each photo is sent the moment it is taken, one page per question.")
        }
    }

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
            Text("The time limit a question starts with. It can also be changed on the Answer tab before each photo.")
        }
    }

    private var llmSection: some View {
        Section {
            NavigationLink("LLM settings", value: Page.llm)
        } footer: {
            Text("The subject of the session, a custom instruction, the language of the explanations, and which model answers each time limit.")
        }
    }

    // MARK: Relay mode, about

    private var relayModeSection: some View {
        Section {
            Button("Use this device as a relay") { model.role = .relay }
        } footer: {
            Text("Other phones can then pair with this device. Meant for an iPad that stays open on a table.")
        }
    }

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
            Text("Installed from Xcode with a free Apple ID, the app stops opening after 7 days. Connect the iPhone to the Mac and press Run in Xcode again. The guides are in the docs folder of the project on the Mac.")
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
