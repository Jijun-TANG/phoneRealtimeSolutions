//  FormParts.swift — small pieces the welcome, sign-in, history and settings screens share:
//  the relay address field, a relay's row, a note with an icon, help for connecting, short texts.

import SwiftUI
import UIKit

/// The field where a relay's address is typed. iOS would otherwise capitalise and autocorrect
/// "my-mac.local".
struct RelayAddressField: View {
    @Binding var address: String
    let submit: @MainActor () -> Void

    var body: some View {
        TextField("my-mac.local", text: $address)
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit { submit() }
            .accessibilityLabel("Relay address")
    }
}

/// A sentence with an icon in front: a warning, an error, a hint. The icon says what kind it is,
/// so the colour is not the only sign.
struct FormNote: View {
    enum Kind { case info, warning, error }

    let text: String
    var kind = Kind.info

    var body: some View {
        Label {
            Text(text).font(.footnote).foregroundStyle(.primary)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch kind {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch kind {
        case .info: Color.secondary
        case .warning: Color.orange
        case .error: Color.red
        }
    }
}

/// One saved relay in a list: what it is, where it is, whether this iPhone is signed in to it.
struct RelayRow: View {
    let relay: RelayProfile
    let isActive: Bool
    let isSignedIn: Bool
    /// "12 ms" / "offline": only known for the active relay.
    var status = ""

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .frame(width: 28)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(relay.name).foregroundStyle(.primary)
                Text(relay.baseURL.absoluteString).font(.caption).foregroundStyle(.secondary)
                if !isSignedIn {
                    Text("Signed out").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if isActive {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Active")
            }
        }
        .contentShape(Rectangle())
    }

    private var symbol: String {
        switch relay.kind {
        case "ipad": "ipad"
        case "iphone": "iphone"
        default: "desktopcomputer"
        }
    }
}

/// "Trouble connecting?": what to check when the relay does not answer, with the two tests that
/// tell a network problem from iOS's local-network permission (Safari needs no such permission).
struct TroubleConnecting: View {
    /// The address being typed or used; empty when there is none yet.
    let address: String
    @State private var isExpanded = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        DisclosureGroup("Trouble connecting?", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Self.checks, id: \.self) { check in
                    Label(check, systemImage: "checkmark.circle").font(.footnote)
                }
            }
            .padding(.vertical, 4)
            if let url = healthURL {
                Link("Test in Safari", destination: url)
            }
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        }
    }

    private static let checks: [String] = [
        "The relay is running on the Mac, started with HOST=0.0.0.0.",
        "This iPhone and the Mac are on the same Wi-Fi.",
        "iOS asked to let AskRelay find devices on your local network: the answer must be Allow. "
            + "It can be changed in Settings › Privacy & Security › Local Network › AskRelay.",
        "The address is the Mac's name followed by .local (on the Mac: scutil --get LocalHostName) "
            + "or its numeric address (on the Mac: ipconfig getifaddr en0). localhost means this iPhone itself.",
        "Test in Safari opens the relay's /healthz address. If Safari shows it and AskRelay still can't connect, "
            + "turn on the Local Network switch.",
    ]

    /// `<address>/healthz`, when what was typed reads as an address.
    private var healthURL: URL? {
        guard let base = RelayAddress.typed(address) else { return nil }
        var text = base.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return URL(string: text + "/healthz")
    }
}

/// How the lists write a date, a duration, a number of things.
enum Shown {
    static func date(_ date: WireDate) -> String {
        date.date.formatted(date: .abbreviated, time: .shortened)
    }

    /// 3240 → "3.2 s".
    static func seconds(ms: Double) -> String {
        String(format: "%.1f s", ms / 1000)
    }

    /// (1, "question") → "1 question"; (3, "question") → "3 questions".
    static func count(_ number: Int, _ noun: String) -> String {
        number == 1 ? "1 \(noun)" : "\(number) \(noun)s"
    }
}

/// The photo of a past question, loaded when asked for: the route needs the token, so the model
/// fetches the bytes. ponytail: the relay keeps one image route per question and it returns the
/// first page of the ask; a `page` parameter on that route would show the others.
struct QuestionPhoto: View {
    let model: AppModel
    let questionID: UUID
    @State private var image: UIImage?
    @State private var isLoading = false
    @State private var hasFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: 12))
                    .accessibilityLabel("Photo of the question")
                Text("The first page of the photo.").font(.caption).foregroundStyle(.secondary)
            } else if isLoading {
                ProgressView("Loading the photo…")
            } else {
                Button("Show the photo", systemImage: "photo") { load() }
                    .buttonStyle(.borderless)
                if hasFailed {
                    FormNote(text: "The photo could not be loaded. The relay may no longer keep it.", kind: .warning)
                }
            }
        }
    }

    private func load() {
        isLoading = true
        hasFailed = false
        Task {
            let data = await model.photo(for: questionID)
            image = data.flatMap { UIImage(data: $0) }
            hasFailed = image == nil
            isLoading = false
        }
    }
}
