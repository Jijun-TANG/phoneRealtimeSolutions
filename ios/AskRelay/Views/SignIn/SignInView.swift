//  SignInView.swift — sign in to one relay with what it offers: a passkey, Apple, Google, or
//  email and password; create an account with an invite code; reset a password with a code
//  printed on the Mac.

import AuthenticationServices
import SwiftUI

/// Signs in to the relay of `model.signIn`, with the ways in that relay offers.
struct SignInView: View {
    /// The text fields, so that Next on the keyboard goes from one to the other.
    enum Field: Hashable { case name, email, password, inviteCode, resetCode, newPassword }

    /// What a link filled in. The screen copies it into its own fields when it changes.
    private struct Prefill: Equatable {
        var mode = SignInMode.signIn
        var email = ""
        var inviteCode = ""
        var resetCode = ""
    }

    @Bindable var model: AppModel
    @State private var mode = SignInMode.signIn
    @State private var name = ""
    @State private var email = ""
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var resetCode = ""
    @State private var newPassword = ""
    @State private var showWhy = false
    @State private var showRelays = false
    @State private var lastFill: Prefill?
    @FocusState private var focus: Field?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    var body: some View {
        NavigationStack {
            Form {
                relaySection
                if let state = model.signIn, state.config != nil {
                    modeSection(state)
                    if mode == .createAccount { inviteSection }
                    if mode != .resetPassword { providerSection(state) }
                    if state.offersEmail { emailSection(state) }
                    whySection(state)
                }
                otherSection
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if isNewRelay { Button("Cancel") { model.cancelSignIn() } }
                }
            }
            .navigationDestination(isPresented: $showRelays) {
                RelaysView(model: model) { showRelays = false }
            }
        }
        // Asks a saved relay what it offers and keeps the nonce for Apple fresh.
        .task(id: model.signIn?.relayURL) { await model.signInAppeared().value }
        .onAppear { fill() }
        .onChange(of: prefill) { fill() }
        .onChange(of: model.signIn?.relayURL) { showRelays = false }
    }

    // MARK: The relay

    /// Which relay this is, and what it said when asked how to sign in: nothing yet, a QR code only, an error.
    @ViewBuilder private var relaySection: some View {
        if let state = model.signIn {
            Section {
                LabeledContent("Relay", value: state.name)
                LabeledContent("Address", value: state.relayURL.absoluteString)
                if state.isLoading {
                    ProgressView("Asking the relay how to sign in…")
                }
                if let note = state.pairingNote {
                    FormNote(text: note)
                }
                if state.config == nil, !state.pairingOnly, let error = state.error {
                    FormNote(text: error.text, kind: .error)
                    Button("Retry") { model.signInAppeared() }
                }
            }
        }
    }

    // MARK: Sign in | Create account

    /// Draws the choice between signing in and a new account, or the way back from a password reset.
    ///
    /// Under it, the warning about a relay reached over plain http.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    @ViewBuilder private func modeSection(_ state: SignInState) -> some View {
        Section {
            if mode == .resetPassword {
                Button("Back to sign in") { mode = .signIn }
            } else {
                Picker("What to do", selection: $mode) {
                    Text("Sign in").tag(SignInMode.signIn)
                    Text("Create account").tag(SignInMode.createAccount)
                }
                .pickerStyle(.segmented)
            }
            if let warning = state.httpWarning {
                FormNote(text: warning, kind: .warning)
            }
        }
    }

    /// The invite code. Apple and Google need it too, so it stands before them.
    private var inviteSection: some View {
        Section {
            TextField("Invite code", text: $inviteCode)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .focused($focus, equals: .inviteCode)
                .submitLabel(.next)
                .onSubmit { focus = .name }
        } header: {
            Text("Invite code")
        } footer: {
            Text(
                "A new account needs an invite code, also with Apple or Google. On the Mac run: uv run python -m app.account invite"
            )
        }
    }

    // MARK: Passkey, Apple, Google

    /// Draws the ways in without a password: a passkey, Apple, Google. Nothing at all when the relay has none of them.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    @ViewBuilder private func providerSection(_ state: SignInState) -> some View {
        // The passkey row belongs to Sign in only: without Apple or Google, Create account has
        // nothing to show here, and an empty section would leave a gap.
        let hasPasskeyRow = mode == .signIn && (state.offersPasskey || state.passkeyNote != nil)
        if hasPasskeyRow || state.offersApple || state.offersGoogle {
            Section {
                if mode == .signIn { passkeyRow(state) }
                if state.offersApple { appleButton(state) }
                if state.offersGoogle {
                    Button("Continue with Google") { continueWithGoogle() }
                        .disabled(state.isBusy)
                }
                if !state.offersEmail { statusRows(state) }
            }
        }
    }

    /// Draws the passkey button, or the reason it cannot work at this address.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    @ViewBuilder private func passkeyRow(_ state: SignInState) -> some View {
        if state.offersPasskey {
            Button("Sign in with a passkey") { signInWithPasskey() }
                .disabled(state.isBusy)
        } else if let note = state.passkeyNote {
            FormNote(text: note)
        }
    }

    /// Draws Apple's button. It waits for the relay's nonce: Apple signs its hash into the identity token.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    private func appleButton(_ state: SignInState) -> some View {
        SignInWithAppleButton(.signIn) { request in
            request.requestedScopes = [.fullName, .email]
            request.nonce = model.signIn?.challenge?.hash
        } onCompletion: { result in
            appleFinished(result)
        }
        .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
        .id(colorScheme)  // the button keeps the style it was made with
        .frame(height: 50)
        .clipShape(.rect(cornerRadius: Theme.Radius.control))
        .disabled(state.challenge == nil || state.isBusy)
    }

    /// Hands the model what Apple's sheet gave: the identity token, and the name at the first sign-in only.
    ///
    /// - Parameter result: `Result<ASAuthorization, any Error>`. A sheet the user closed is told apart from an error.
    private func appleFinished(_ result: Result<ASAuthorization, any Error>) {
        switch result {
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                let data = credential.identityToken, let token = String(data: data, encoding: .utf8)
            else {
                model.appleSignInFailed(canceled: false)
                return
            }
            let name = [credential.fullName?.givenName, credential.fullName?.familyName].compactMap { $0 }.joined(
                separator: " ")
            model.signInWithApple(identityToken: token, name: name, inviteCode: inviteForProvider)
        case .failure(let error):
            model.appleSignInFailed(canceled: (error as? ASAuthorizationError)?.code == .canceled)
        }
    }

    /// Opens the system's web sign-in sheet: Google's page, or the relay's own page for a passkey.
    ///
    /// Closing the sheet is not an error: the model ends the attempt quietly on `CancellationError`.
    ///
    /// - Parameters:
    ///   - url: `URL`, the page.
    ///   - scheme: `String`, the one of the address that ends the sign-in.
    /// - Returns: `URL`, that address, with a code or a refusal in it, not checked yet.
    /// - Throws: `CancellationError` when the user closed the sheet, else what the system reports.
    private func openWebSheet(_ url: URL, _ scheme: String) async throws -> URL {
        do {
            return try await webAuthenticationSession.authenticate(
                using: url, callback: .customScheme(scheme), preferredBrowserSession: nil, additionalHeaderFields: [:])
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw CancellationError()
        }
    }

    /// Signs in on Google's page.
    private func continueWithGoogle() {
        focus = nil
        model.signInWithGoogle(inviteCode: inviteForProvider) { url, scheme in
            try await openWebSheet(url, scheme)
        }
    }

    /// Signs in on the relay's page: that is where a passkey works.
    private func signInWithPasskey() {
        focus = nil
        model.signInWithPasskey { url, scheme in
            try await openWebSheet(url, scheme)
        }
    }

    /// The invite code for Apple and Google, which create an account at their first sign-in. Empty when signing in.
    private var inviteForProvider: String {
        mode == .createAccount ? inviteCode.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    // MARK: Email and password

    /// Draws the form of the mode: sign in, create an account, or reset the password.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    private func emailSection(_ state: SignInState) -> some View {
        Section {
            if mode == .createAccount {
                TextField("Name", text: $name)
                    .textContentType(.name)
                    .focused($focus, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { focus = .email }
            }
            TextField("Email", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .email)
                .submitLabel(.next)
                .onSubmit { focus = mode == .resetPassword ? .resetCode : .password }
            if mode == .resetPassword {
                resetFields
            } else {
                SecureField("Password", text: $password)
                    .textContentType(mode == .createAccount ? .newPassword : .password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit { submit() }
            }
            statusRows(state)
            Button(submitTitle) { submit() }
                .disabled(state.isBusy)
            if mode == .signIn {
                Button("Forgot password?") { mode = .resetPassword }
            }
        } header: {
            Text(emailHeader)
        } footer: {
            Text(emailFooter)
        }
    }

    /// In place of the password: the code printed on the Mac, and the new password.
    @ViewBuilder private var resetFields: some View {
        TextField("Reset code", text: $resetCode)
            .textInputAutocapitalization(.characters)
            .autocorrectionDisabled()
            .focused($focus, equals: .resetCode)
            .submitLabel(.next)
            .onSubmit { focus = .newPassword }
        SecureField("New password", text: $newPassword)
            .textContentType(.newPassword)
            .focused($focus, equals: .newPassword)
            .submitLabel(.go)
            .onSubmit { submit() }
    }

    /// Says what went wrong with the last attempt, and that one is on its way.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    @ViewBuilder private func statusRows(_ state: SignInState) -> some View {
        if let error = state.error {
            FormNote(text: error.text, kind: .error)
        }
        if state.isBusy {
            ProgressView("Signing in…")
        }
    }

    /// The words on the button that sends the form.
    ///
    /// Here and below the mode is compared with `==`, not switched over: a new one in Core must not stop this file from
    /// compiling.
    private var submitTitle: String {
        if mode == .createAccount { return "Create account" }
        return mode == .resetPassword ? "Set the new password and sign in" : "Sign in"
    }

    /// The title of the form.
    private var emailHeader: String {
        if mode == .createAccount { return "New account" }
        return mode == .resetPassword ? "Reset the password" : "Email and password"
    }

    /// The rule for a new password, or how to get a reset code and what the reset undoes.
    private var emailFooter: String {
        if mode == .createAccount {
            return "Use 8 characters or more, and not your email. No email is ever sent."
        }
        if mode == .resetPassword {
            return
                "No email is sent. On the Mac, in the relay-py folder, run: uv run python -m app.account reset <your email>, "
                + "then type the code it prints (valid 1 hour). The new password signs every device out "
                + "and removes this account's passkeys: add them again afterwards, on the relay's page."
        }
        return "No email is ever sent."
    }

    /// Sends the form on screen. Go on the keyboard comes here too, even when the button is disabled.
    private func submit() {
        guard model.signIn?.isBusy == false else { return }
        focus = nil
        if mode == .createAccount {
            model.signUp(name: name, email: email, password: password, inviteCode: inviteCode)
        } else if mode == .resetPassword {
            model.resetPassword(email: email, code: resetCode, newPassword: newPassword)
        } else {
            model.signInWithEmail(email, password: password)
        }
    }

    // MARK: Why a button is missing, other relays

    /// Explains a missing Apple or Google button to who asks.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`, nothing when both are there.
    @ViewBuilder private func whySection(_ state: SignInState) -> some View {
        if let note = state.missingProvidersNote {
            Section {
                DisclosureGroup("Why is there no Apple or Google button?", isExpanded: $showWhy) {
                    Text(note).font(.footnote)
                }
            }
        }
    }

    /// The way to another relay, and what to check when this one does not answer.
    private var otherSection: some View {
        Section {
            Button("Use another relay") { showRelays = true }
            TroubleConnecting(address: model.signIn?.relayURL.absoluteString ?? "")
        }
    }

    /// A relay this phone has not saved yet: Cancel goes back to where the user came from.
    private var isNewRelay: Bool {
        guard let url = model.signIn?.relayURL else { return false }
        return model.relay(at: url) == nil
    }

    // MARK: What a link filled in

    /// What the last link filled in, as the model has it.
    private var prefill: Prefill {
        guard let state = model.signIn else { return Prefill() }
        return Prefill(mode: state.mode, email: state.email, inviteCode: state.inviteCode, resetCode: state.resetCode)
    }

    /// Opens the form an invite or reset link asks for, with its code typed in.
    ///
    /// Done once per link (coming back from the list of relays must not undo the user's choice), and an empty value
    /// never erases what the user typed.
    private func fill() {
        let filled = prefill
        guard filled != lastFill else { return }
        lastFill = filled
        mode = filled.mode
        if !filled.email.isEmpty { email = filled.email }
        if !filled.inviteCode.isEmpty { inviteCode = filled.inviteCode }
        if !filled.resetCode.isEmpty { resetCode = filled.resetCode }
    }
}
