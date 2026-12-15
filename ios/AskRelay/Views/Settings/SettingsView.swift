//  SettingsView.swift — the Settings tab: account, relay, direct mode, capture (confirm before
//  sending), answers, LLM settings, Relay mode, about.

import SwiftUI

/// The Settings tab.
struct SettingsView: View {
    /// The screens one level below.
    private enum Page: Hashable { case account, relays, llm }

    @Bindable var model: AppModel
    @State private var sessionStarted = false

    var body: some View {
        Form {
            if !model.isDirect { accountSection }  // an account is a relay's
            relaySection
            DirectModeSection(model: model)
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
    /// `body` gives it to SwiftUI, which calls it when one of the links in `accountSection`, `relaySection` or
    /// `llmSection` is tapped. A link carries only a `Page`, and this is the one place that knows the screen behind it.
    /// All of these screens share the same `AppModel`.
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
    ///
    /// `body` puts it at the top. Each time the tab appears, `AppModel.refreshAccount` asks the relay who is signed in,
    /// and the name and the email follow when the answer is there. With a relay that has no accounts the row keeps the
    /// words "Account and sign out", and `AccountView` then offers nothing else.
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

    /// The active relay and how it answers, the way to the others, a new session, the practice page. In direct mode no
    /// relay is in use: choosing one from the list ends the mode.
    ///
    /// It comes after `accountSection`, which direct mode leaves out, and before `DirectModeSection`. The status is
    /// what `AppModel` saw last: looking at this screen sends no request to `/healthz`. "Start a new session" calls
    /// `AppModel.newSession`, which ends the old session on the relay, takes the cards off the Answer tab and opens
    /// another session. The line that says so appears right away, before the relay has answered. The practice page
    /// opens in Safari with the phone's token in its address, and only a Mac has one, so there is no link when the
    /// relay is a device in Relay mode, nor in direct mode.
    private var relaySection: some View {
        Section {
            if model.isDirect {
                Text("Not in use: direct mode is on.").foregroundStyle(Theme.soft)
            } else if let relay = model.activeRelay {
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
    ///
    /// Each control writes straight into `AppModel.settings`, which stores the change on the phone at once. The answer
    /// screen looks there when it needs to know: `AppModel.shutter` at the tap on the photo button, `PhotoTaker` when
    /// it makes the photo, and `AnswerView` before it lets the phone vibrate.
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
    ///
    /// It stands between `captureSection` and `llmSection`. The limits to choose from are the relay's own:
    /// `AppModel.ensureSession` takes them over when it opens a session. `AppModel.ask` copies the chosen one into each
    /// new question, so one that is on its way, or tried again, keeps the limit it started with. "Speak answers" is
    /// looked at when an answer arrives, in `AppModel.apply`.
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
    ///
    /// The link leads through `destination` to `LLMSettingsView`. An LLM, a large language model, is the program that
    /// reads the photo and answers; the relay is what talks to it.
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
    ///
    /// `body` puts it last, after `RelayModeSection`. The first row comes from `version`, the others from
    /// `AppModel.activeRelay`, the same relay that `relaySection` shows. In direct mode there is no relay to show, and
    /// only the version is left. Nothing in it can be tapped.
    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: Self.version)
            if let relay = model.activeRelay, !model.isDirect {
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
    ///
    /// `aboutSection` shows it in its first row. Both numbers are set in the Xcode project, and Xcode writes them into
    /// the app when it builds it. A question mark stands for one that is missing.
    private static var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
