//  TroubleConnecting.swift — what to check when a relay does not answer.

import SwiftUI

/// "Trouble connecting?": what to check when the relay does not answer, with the two tests that
/// tell a network problem from iOS's local-network permission (Safari needs no such permission).
struct TroubleConnecting: View {
    /// The address being typed or used; empty when there is none yet.
    let address: String
    @State private var isExpanded = false

    var body: some View {
        DisclosureGroup("Trouble connecting?", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                ForEach(Self.checks, id: \.self) { check in
                    Label(check, systemImage: "checkmark.circle").font(.footnote)
                }
            }
            .padding(.vertical, Theme.Space.xs)
            if let url = healthURL {
                Link("Test in Safari", destination: url)
            }
            OpenSettingsButton()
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
        RelayAddress.typed(address).flatMap { RelayAddress.page("/healthz", of: $0) }
    }
}
