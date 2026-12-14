//  MainTabs.swift — the scanner's three tabs: Answer (the camera), History, Settings.

import SwiftUI

/// The app as a scanner, once it has a relay: its three tabs.
struct MainTabs: View {
    @Bindable var model: AppModel
    @State private var tab: MainTab = .answer
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $tab) {
            Tab("Answer", systemImage: "camera.viewfinder", value: MainTab.answer) {
                // The camera runs only while its tab is on screen and the app is not in the background.
                AnswerView(model: model, isActive: tab == .answer && scenePhase != .background)
            }
            Tab("History", systemImage: "clock", value: MainTab.history) {
                NavigationStack { HistoryView(model: model) }
            }
            Tab("Settings", systemImage: "gearshape", value: MainTab.settings) {
                NavigationStack { SettingsView(model: model) }
            }
        }
    }
}
