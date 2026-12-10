//  Components.swift — small pieces more than one screen shows: the notice banner, the relay's
//  status dot.

import SwiftUI
import UIKit

/// The banner for `model.notice`: the sentence, what to try, and the buttons that help.
/// It draws nothing while there is no notice, so a screen can place it unconditionally.
struct NoticeBanner: View {
    @Bindable var model: AppModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let notice = model.notice {
            // A long notice at a large text size scrolls instead of pushing the screen away.
            // ponytail: a fixed ceiling, not a share of the screen's height.
            ViewThatFits(in: .vertical) {
                content(notice)
                ScrollView { content(notice) }
            }
            .frame(maxHeight: 340)
            .background(.regularMaterial)
        }
    }

    private func content(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(notice.text)
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                closeButton
            }
            if let help = notice.help {
                Text(help).font(.footnote).foregroundStyle(.secondary)
            }
            if model.canRetryContact || notice.offersSettings || notice.testURL != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { actions(notice) }
                    VStack(alignment: .leading, spacing: 8) { actions(notice) }
                }
                .controlSize(.large)  // targets of 44 points or more
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var closeButton: some View {
        Button {
            model.dismissNotice()
        } label: {
            Image(systemName: "xmark").font(.subheadline.weight(.semibold)).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel("Close this message")
    }

    @ViewBuilder private func actions(_ notice: Notice) -> some View {
        if model.canRetryContact {
            Button("Retry") { model.retryContact() }
                .buttonStyle(.borderedProminent)
                .disabled(model.isConnecting)
        }
        if notice.offersSettings {
            Button("Open Settings") { openSystemSettings() }
                .buttonStyle(.bordered)
        }
        if let url = notice.testURL {
            // Safari needs no local-network permission: if it shows the relay, the permission is what is missing.
            Link("Test in Safari", destination: url)
                .buttonStyle(.bordered)
        }
    }

    private func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}

/// Green, red or grey for the active relay. The colour is doubled by a VoiceOver label here and by
/// `model.status.text` next to it on screen.
struct StatusDot: View {
    @Bindable var model: AppModel

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .accessibilityLabel(model.status.label)
    }

    private var color: Color {
        if model.status.isOnline { return .green }
        if model.status == .offline { return .red }
        return .gray
    }
}
