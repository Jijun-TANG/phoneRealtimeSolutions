//  ApiSamples.swift — one small view per API family, in the spelling the screens should copy.
//  Compiled by `check.sh` with the app (never by Xcode: it lives outside ios/AskRelay). It uses no Core
//  type, so it also compiles against an old commit. Everything here is `Sample…` and does nothing useful.

import Accessibility
import AuthenticationServices
import PhotosUI
import SwiftUI

// MARK: - A model, a route, a root view

@MainActor @Observable
final class SampleModel {
    enum Route { case welcome, signIn, main }
    struct Row: Identifiable, Hashable { let id: UUID; var title: String; var count: Int }

    var route = Route.welcome
    var rows: [Row] = []
    var confirm = true
    var deadline = 10
    var notice: String?
    var pending: URL?
    var shots = 0
    var haptics = true

    func handle(link: URL) {}
    func reload() -> Task<Void, Never> { Task {} }
    func search(_ text: String) {}
    func remove(_ row: Row) {}
    func prepare() async {}
    func signIn(present: @escaping @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL) {}
    func appleSignIn(token: String, name: String) {}
    func appleFailed(canceled: Bool) {}
}

/// `@Bindable var model`, an exhaustive `switch` over the route (no `default`), a deep link, a
/// confirmation that presents an optional value, and an alert.
struct SampleRootView: View {
    @Bindable var model: SampleModel
    @State private var showAlert = false

    var body: some View {
        content
            .onOpenURL { model.handle(link: $0) }
            .confirmationDialog("Add this relay?", isPresented: isAsking, titleVisibility: .visible, presenting: model.pending) { url in
                Button("Add \(url.host() ?? "relay")") { model.pending = nil }
                Button("Cancel", role: .cancel) { model.pending = nil }
            } message: { url in
                Text(url.absoluteString)
            }
            .alert("Could not connect", isPresented: $showAlert) {
                Button("Retry") { model.notice = nil }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(model.notice ?? "")
            }
    }

    @ViewBuilder private var content: some View {
        switch model.route {
        case .welcome: Text("Welcome")
        case .signIn: SampleSignInView(model: model)
        case .main: SampleTabs(model: model)
        }
    }

    /// A Bool binding derived from an optional. `Binding(get:set:)` takes `@Sendable` closures that do
    /// not inherit the view's main actor: say `@MainActor in` when they touch the model.
    private var isAsking: Binding<Bool> {
        Binding(get: { @MainActor in model.pending != nil }, set: { @MainActor in if !$0 { model.pending = nil } })
    }
}

// MARK: - Tabs (iOS 18), scene phase

enum SampleTab: Hashable { case answer, history, settings }

struct SampleTabs: View {
    @Bindable var model: SampleModel
    @State private var tab: SampleTab = .answer
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $tab) {
            Tab("Answer", systemImage: "camera.viewfinder", value: SampleTab.answer) {
                SampleAnswerView(model: model, isActive: tab == .answer && scenePhase != .background)
            }
            Tab("History", systemImage: "clock", value: SampleTab.history) {
                NavigationStack { SampleHistoryView(model: model) }
            }
            Tab("Settings", systemImage: "gearshape", value: SampleTab.settings) {
                NavigationStack { SampleSettingsView(model: model) }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.notice = nil }
        }
    }
}

// MARK: - Lifecycle, haptics, photo picker, bottom bar, announcements

struct SampleAnswerView: View {
    @Bindable var model: SampleModel
    let isActive: Bool
    @State private var photoItem: PhotosPickerItem?
    @State private var torch = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if let notice = model.notice {
                        Label(notice, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Page \(model.shots) of 4").font(.caption).foregroundStyle(.secondary)
                    Text("Size \(Text("1568 px").bold())")  // styled part: interpolate a Text (Text + Text is deprecated)
                    Image(uiImage: UIImage())
                        .resizable().scaledToFit()
                        .clipShape(.rect(cornerRadius: 12))
                }
                .padding(12)
            }
            bar
        }
        .background(Color(uiColor: .systemBackground))  // not Color(.systemBackground)
        // Inside `.task` the view's main actor is inherited: no `await` to touch the model or UIKit.
        .task(id: isActive) {
            if isActive {
                UIApplication.shared.isIdleTimerDisabled = true
                await model.prepare()
            } else {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    model.shots += image.size.width > 0 ? 1 : 0
                }
            }
        }
        .onChange(of: model.rows.count) { announce("Answer ready") }
        .sensoryFeedback(trigger: model.shots) { _, _ in model.haptics ? .impact : nil }
        .sensoryFeedback(.success, trigger: model.rows.count)
    }

    /// Three buttons side by side when they fit, stacked when they do not (large text).
    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons }
            VStack(spacing: 8) { buttons }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder private var buttons: some View {
        // The label closure of PhotosPicker is `@Sendable`: constants only, no model, no @State.
        PhotosPicker(selection: $photoItem, matching: .images) {
            Image(systemName: "photo.on.rectangle").font(.title2).frame(width: 56, height: 56)
        }
        .accessibilityLabel("Choose a photo from the library")
        Button { model.shots += 1 } label: {
            Label(model.confirm ? "Take photo" : "Take photo and send", systemImage: "camera.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .disabled(!isActive)
        Button { torch.toggle() } label: {
            Image(systemName: torch ? "flashlight.on.fill" : "flashlight.off.fill")
        }
        .accessibilityLabel(torch ? "Turn the light off" : "Turn the light on")
        Button("Open Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }
}

// MARK: - Lists: navigation by value, search, pull to refresh, swipe, empty state

struct SampleHistoryView: View {
    @Bindable var model: SampleModel
    @State private var query = ""

    var body: some View {
        List {
            ForEach(model.rows) { row in
                NavigationLink(value: row.id) {
                    LabeledContent(row.title, value: "\(row.count) questions")
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { model.remove(row) }
                }
            }
            .onDelete { offsets in model.rows.remove(atOffsets: offsets) }
        }
        .overlay {
            if model.rows.isEmpty {
                ContentUnavailableView("No sessions yet", systemImage: "clock", description: Text("Questions you ask appear here."))
            }
        }
        .navigationTitle("History")
        .navigationDestination(for: UUID.self) { id in
            Text(id.uuidString).navigationBarTitleDisplayMode(.inline)
        }
        .searchable(text: $query, prompt: "Search past questions")
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { model.search(query) }
        }
        // `.refreshable` takes a `@Sendable` closure that is NOT on the main actor: one `await` for the call and its value.
        .refreshable { await model.reload().value }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reload", systemImage: "arrow.clockwise") { _ = model.reload() }
            }
        }
    }
}

// MARK: - Forms: sections, toggles, pickers, drafts, links, disclosure, sheet

struct SampleSettingsView: View {
    @Bindable var model: SampleModel
    @State private var subject = ""
    @State private var instruction = ""
    @State private var showSheet = false
    @State private var showWhy = false

    var body: some View {
        Form {
            Section {
                Toggle("Confirm before sending", isOn: $model.confirm)
            } header: {
                Text("Capture")
            } footer: {
                Text("Off: the photo is sent the moment it is taken.")
            }
            Section("Answers") {
                Picker("Seconds to answer", selection: $model.deadline) {
                    ForEach([5, 10, 30, 60], id: \.self) { Text("\($0) s").tag($0) }
                }
                .pickerStyle(.segmented)
                LabeledContent("Model") { Text("set on the Mac").foregroundStyle(.secondary) }
            }
            Section("Question") {
                TextField("Subject", text: $subject)
                    .onSubmit { model.notice = subject }
                TextField("Instruction", text: $instruction, axis: .vertical)
                    .lineLimit(4)
            }
            Section {
                DisclosureGroup("Why is there no Apple button?", isExpanded: $showWhy) {
                    Text("The relay does not offer it.").font(.footnote)
                }
                if let url = URL(string: "https://example.com") {
                    Link("Open the practice page", destination: url)
                }
                Button("About") { showSheet = true }
                Button("Sign out", role: .destructive) { model.route = .signIn }
            }
        }
        .navigationTitle("Settings")
        .scrollDismissesKeyboard(.interactively)
        .onDisappear { model.notice = subject }
        .sheet(isPresented: $showSheet) { SampleAboutSheet() }
    }
}

struct SampleAboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                ProgressView()
                ProgressView("Loading…")
                Text("Version 1.0").font(.title3.weight(.semibold))
            }
            .navigationTitle("About")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Sign-in: fields, focus, Sign in with Apple, the web sign-in sheet

struct SampleSignInView: View {
    enum Field: Hashable { case email, password }

    @Bindable var model: SampleModel
    @State private var email = ""
    @State private var password = ""
    @State private var isSignUp = false
    @FocusState private var focus: Field?
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    var body: some View {
        Form {
            Picker("Mode", selection: $isSignUp) {
                Text("Sign in").tag(false)
                Text("Create account").tag(true)
            }
            .pickerStyle(.segmented)
            TextField("Email", text: $email)
                .textContentType(.username).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focus, equals: .email)
                .submitLabel(.next)
                .onSubmit { focus = .password }
            SecureField("Password", text: $password)
                .textContentType(isSignUp ? .newPassword : .password)
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit { submit() }
            Button(isSignUp ? "Create account" : "Sign in", action: submit)
                .disabled(email.isEmpty || password.isEmpty)
            Button("Continue with Google") {
                model.signIn { url, scheme in
                    do {
                        return try await webAuthenticationSession.authenticate(
                            using: url, callback: .customScheme(scheme), preferredBrowserSession: nil, additionalHeaderFields: [:])
                    } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                        throw CancellationError()
                    }
                }
            }
            SignInWithAppleButton(.signIn) { request in
                request.requestedScopes = [.fullName, .email]
                request.nonce = "hash"
            } onCompletion: { result in
                switch result {
                case .success(let authorization):
                    guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                          let data = credential.identityToken, let token = String(data: data, encoding: .utf8) else {
                        model.appleFailed(canceled: false)
                        return
                    }
                    let name = [credential.fullName?.givenName, credential.fullName?.familyName].compactMap { $0 }.joined(separator: " ")
                    model.appleSignIn(token: token, name: name)
                case .failure(let error):
                    model.appleFailed(canceled: (error as? ASAuthorizationError)?.code == .canceled)
                }
            }
            .signInWithAppleButtonStyle(.black)
            .frame(height: 50)
        }
        .scrollDismissesKeyboard(.interactively)
        .onAppear { focus = .email }
    }

    private func submit() {
        model.route = .main
    }
}

// MARK: - A card with a callback, shapes, colours, a timeline

struct SampleCard: View {
    let title: String
    let late: Bool
    /// A stored action that goes into `Button(action:)` is typed `@MainActor () -> Void`
    /// (a plain `() -> Void` there is the warning "converting non-Sendable function value…").
    let retry: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 56, weight: .heavy, design: .rounded)).minimumScaleFactor(0.35).lineLimit(2)
                Spacer()
                Text(late ? "late" : "in time").font(.caption.weight(.semibold))
                    .foregroundStyle(late ? Color.red : Color.secondary)
            }
            Button("Try again", action: retry).buttonStyle(.bordered)
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                ZStack {
                    Circle().stroke(Color(uiColor: .tertiarySystemFill), lineWidth: 7)
                    Circle().trim(from: 0, to: context.date.timeIntervalSinceNow < 0 ? 0.5 : 1)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 64, height: 64)
            }
            .accessibilityElement(children: .combine)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay(alignment: .topTrailing) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Correct")
        }
    }
}

// MARK: - Rendering a view to an image

@MainActor func sampleRender() -> Data? {
    let renderer = ImageRenderer(content: Text("Question 7").frame(width: 390, height: 300))
    renderer.scale = 3
    return renderer.uiImage?.jpegData(compressionQuality: 0.7)
}
