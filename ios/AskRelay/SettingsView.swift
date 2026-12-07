//  SettingsView.swift — pick the relay (Mac or iPad), image size, speech, session, role.

import SwiftUI

struct SettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(model.relays) { relay in
                        Button { model.select(relay) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: relay.kind == "mac" ? "desktopcomputer" : "ipad")
                                    .frame(width: 28).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(relay.name).foregroundStyle(.primary)
                                    Text(relay.baseURL.absoluteString).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if relay.id == model.activeRelay?.id {
                                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                                    Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Active")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)  // a row, not a tinted link
                        .swipeActions {
                            Button("Remove", role: .destructive) { model.remove(relay) }
                        }
                    }
                } header: {
                    Text("Relay device")
                } footer: {
                    Text("To add a relay, scan its pairing QR code with the Camera app. A Mac shows it with “app.pair”. An iPad shows it in Relay mode.")
                }

                Section("Answers") {
                    Picker("Photo size", selection: $model.maxLongEdge) {
                        Text("1280 px (fastest)").tag(1280)
                        Text("1568 px").tag(1568)
                        Text("2048 px (small print)").tag(2048)
                    }
                    Toggle("Speak answers", isOn: $model.speakAnswers)
                }

                if !model.profiles.isEmpty {
                    Section {
                        ForEach(model.deadlines, id: \.self) { seconds in
                            LabeledContent("\(seconds) s", value: model.profiles[String(seconds)] ?? "")
                        }
                    } header: {
                        Text("Who answers each deadline")
                    } footer: {
                        Text("Set on the relay (PROFILE_5 … PROFILE_60).")
                    }
                }

                Section("Session") {
                    Button("Start a new session") {
                        model.newSession()
                        dismiss()
                    }
                    if let relay = model.activeRelay, relay.kind == "mac", let token = model.token(for: relay),
                       let url = URL(string: relay.baseURL.absoluteString + "/#t=" + token) {
                        Link("Open the practice page", destination: url)
                    }
                }

                Section {
                    Button("Use this device as a relay") {
                        model.role = .relay
                        dismiss()
                    }
                } footer: {
                    Text("Other phones can then pair with this device. Meant for an iPad that stays open on a table.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var statusText: String {
        switch model.status {
        case .online(let ms): "\(ms) ms"
        case .offline: "offline"
        case .unknown: ""
        }
    }
}
