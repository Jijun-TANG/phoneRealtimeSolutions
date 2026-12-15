//  NoticeBanner.swift — the banner on top of every screen: what went wrong, and the buttons that help.

import SwiftUI

/// The banner for `model.notice`: the sentence, what to try, and the buttons that help.
/// It draws nothing while there is no notice, so a screen can place it unconditionally.
struct NoticeBanner: View {
    @Bindable var model: AppModel
    /// How tall the notice is when nothing limits it.
    @State private var height: CGFloat = 0
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        if let notice = model.notice {
            // As tall as its text. A long notice at a large text size scrolls instead of covering the
            // screen: with the phone on its side the buttons of answer mode must stay in sight.
            // ponytail: two fixed ceilings, not a share of the screen's height.
            ScrollView {
                content(notice)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        height = $0
                    }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(height, verticalSizeClass == .compact ? 176 : 340))
            .panel(line: .bottom)
        }
    }

    /// Draws the notice itself: the sentence with its cross, what to try, and the buttons when one can help.
    ///
    /// `body` calls it whenever `AppModel.notice` holds something, and measures the result, to know how much room the
    /// banner needs. The sentences arrive ready made: `Notice` has written them. `actions` is called twice, for a row
    /// and for a column of buttons, and SwiftUI uses the first that fits. Because `RootView` places the banner at the
    /// top of every screen, the same notice is seen wherever the user is.
    ///
    /// - Parameter notice: `Notice`.
    /// - Returns: `some View`.
    private func content(_ notice: Notice) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .top, spacing: Theme.Space.s) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.warn)
                    .accessibilityHidden(true)
                Text(notice.text)
                    .font(.subheadline).foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                closeButton
            }
            if let help = notice.help {
                Text(help).font(.footnote).foregroundStyle(Theme.soft)
            }
            if model.canRetryContact || notice.offersSettings || notice.testURL != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.s) { actions(notice) }
                    VStack(alignment: .leading, spacing: Theme.Space.s) { actions(notice) }
                }
                .buttonStyle(SheetButtonStyle())
            }
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The cross, at the right of the sentence.
    ///
    /// `content` puts it beside the sentence of every notice. The tap calls `AppModel.dismissNotice`, which empties
    /// `AppModel.notice`, and the banner leaves the screen. It closes the message and nothing else: an address that
    /// still waits for its relay is kept, and `AppModel.sceneBecameActive` may try it again when the app comes back to
    /// the front.
    private var closeButton: some View {
        Button {
            model.dismissNotice()
        } label: {
            Image(systemName: "xmark").font(.subheadline.weight(.semibold)).frame(width: 44, height: 44)
                .contentShape(.rect)  // the whole square answers a tap, not only the strokes of the cross
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.soft)
        .accessibilityLabel("Close this message")
    }

    /// Draws the buttons that can help with this notice: try again, iOS's Settings, the test in Safari.
    ///
    /// `content` calls it, and only when at least one of the buttons applies. "Retry" calls `AppModel.retryContact`,
    /// which takes the banner away and tries the kept address or code once more; without an answer the banner comes
    /// back. The button is grey while the app is still trying by itself. The other buttons lead out of the app:
    /// `OpenSettingsButton` opens AskRelay's page in iOS's Settings, and the link shows the relay's `/healthz` in
    /// Safari.
    ///
    /// - Parameter notice: `Notice`.
    /// - Returns: `some View`.
    @ViewBuilder private func actions(_ notice: Notice) -> some View {
        if model.canRetryContact {
            Button("Retry") { model.retryContact() }
                .buttonStyle(SheetButtonStyle(isNextStep: true))
                .disabled(model.isConnecting)
        }
        if notice.offersSettings {
            OpenSettingsButton()
        }
        if let url = notice.testURL {
            // Safari needs no local-network permission: if it shows the relay, the permission is what is missing.
            Link("Test in Safari", destination: url)
        }
    }
}
