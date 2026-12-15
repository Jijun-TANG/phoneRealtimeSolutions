//  AskRelayApp.swift — entry point and root view: which screen the app is on, links that open the
//  app, the question before a link adds a relay, and the banner every screen shares.

import Accessibility
import SwiftUI

/// The app: one window, and the one model every screen shares.
@main
struct AskRelayApp: App {
    @State private var model = AppModel(environment: .live())

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}

/// The screen the model's route names, with what all of them share: the tint, the banner, the links, one alert.
struct RootView: View {
    @Bindable var model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        screen
            .safeAreaInset(edge: .top, spacing: 0) { NoticeBanner(model: model) }
            .tint(Theme.pen)  // once, for every screen
            // askrelay://pair?… and askrelay://account?… (an invite, a password reset, a one-time code). The web
            // sign-in sheet receives its own askrelay://auth?… answer; the model ignores that one if it comes here.
            .onOpenURL { model.handle(link: $0) }
            .onChange(of: scenePhase) { _, phase in
                // The moment iOS's local-network alert closes: a first request it failed is sent again.
                if phase == .active { model.sceneBecameActive() }
            }
            .onChange(of: model.notice) { _, notice in
                if let notice { AccessibilityNotification.Announcement(notice.text).post() }
            }
            .alert(model.pendingLink?.title ?? "", isPresented: isAskingAboutLink, presenting: model.pendingLink) { _ in
                Button("Continue") { model.confirmPendingLink() }
                Button("Cancel", role: .cancel) { model.dismissPendingLink() }
            } message: { link in
                Text(link.question)
            }
    }

    /// The one place a screen is chosen. Every case is named: a new route does not compile until it has a screen.
    ///
    /// `RootView.body` places it below the banner that all screens share. No code jumps from one of these screens to
    /// another: SwiftUI draws this again as soon as `AppModel.route` gives a different answer, for instance after
    /// `AppModel.setToken` has stored a token, or when the device becomes a relay.
    @ViewBuilder private var screen: some View {
        switch model.route {
        case .relayMode: RelayModeView(model: model)
        case .signIn: SignInView(model: model)
        case .tabs: MainTabs(model: model)
        case .welcome: WelcomeView(model: model)
        }
    }

    /// True while a link to an unknown relay waits for the user's yes. Each button says what happens
    /// to the link, so closing the alert changes nothing by itself: whichever of the two SwiftUI
    /// does first (reset this, call the button), the answer is the same.
    ///
    /// `AppModel.handle` fills `pendingLink`, and that makes this true and brings up the alert in `RootView.body`. It
    /// turns false again once `confirmPendingLink` or `dismissPendingLink` has emptied it.
    private var isAskingAboutLink: Binding<Bool> {
        Binding(get: { @MainActor in model.pendingLink != nil }, set: { @MainActor _ in })
    }
}
