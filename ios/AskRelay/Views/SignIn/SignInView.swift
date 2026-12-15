//  SignInView.swift — sign in to one relay with what it offers: its page, open to everyone; or, for an
//  account made on the relay itself, a passkey, Apple, Google, or email and password. Create such an
//  account; reset its password with a code printed on the Mac.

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
    /// The forms for accounts made on the relay itself, where its page is the way in for everyone.
    @State private var usesOwnAccount = false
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
                    if state.offersOnline { pageSection(state) }
                    if !state.offersOnline || usesOwnAccount {
                        modeSection(state)
                        if mode == .createAccount, state.needsInvite { inviteSection }
                        if mode != .resetPassword { providerSection(state) }
                        if state.offersEmail { emailSection(state) }
                    }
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
    ///
    /// It stands on top whatever the relay has said, and until the relay has answered only `otherSection` is there
    /// besides it. `loadSignInConfig` fills `AppModel.signIn` meanwhile, and the spinner, the sentence about pairing or
    /// the error follow by themselves. Retry calls `signInAppeared` once more. What goes wrong later, in a sign-in
    /// itself, is the business of `statusRows`.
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

    // MARK: The relay's page

    /// Draws the way in for everyone: the relay's page, where one also makes an account.
    ///
    /// Who has an account made on the relay itself finds its forms behind the second button.
    ///
    /// `body` draws it when `SignInState.offersOnline` is true. The first button calls `signInOnPage`, and from then on
    /// `isBusy` keeps both buttons grey until the web sheet has closed and the relay has answered. The second button
    /// sets `usesOwnAccount`, and `body` adds the forms of the relay below. `statusRows` moves down there with them, so
    /// that a message is on screen only once.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    private func pageSection(_ state: SignInState) -> some View {
        Section {
            Button("Continue with Google or email") { signInOnPage() }
                .disabled(state.isBusy)
            if !usesOwnAccount {
                statusRows(state)
                Button("Use a password made on this relay") { usesOwnAccount = true }
                    .disabled(state.isBusy)
            }
        } footer: {
            Text(
                "Opens the page of your relay, with Apple too where the relay offers it. New here? You make your account there."
            )
        }
    }

    // MARK: Sign in | Create account

    /// Draws the choice between signing in and a new account, or the way back from a password reset.
    ///
    /// Under it, the warning about a relay reached over plain http.
    ///
    /// `body` draws it on top of the forms of the relay: at once where the relay has no page for everyone, otherwise
    /// when the user has asked for them in `pageSection`. The choice made here decides what `body` draws next:
    /// `inviteSection` only for a new account, `providerSection` for everything but a reset, and other fields in
    /// `emailSection`. What was typed already stays when the mode changes. `fill` sets the mode too, when a link has
    /// brought a code.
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
    ///
    /// `body` draws it while Create account is chosen and `SignInState.needsInvite` is true. `fill` writes the code of
    /// an invite link into it. `submit` sends the code with the form, and `inviteForProvider` hands it to Apple's and
    /// Google's way in.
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
    /// `body` draws it between the invite code and the email form, and leaves it out during a reset. Each way in opens
    /// a sheet of the system: Apple its own, a passkey and Google the one with a web page. While any sign-in is on its
    /// way `isBusy` turns all the buttons grey, because `attemptSignIn` would not begin a second one. The messages
    /// stand here only on a relay without an email form, otherwise in `emailSection`.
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
    /// `providerSection` asks for it only while Sign in is chosen, because a passkey belongs to an account that exists
    /// already. The button calls `signInOnPage`: the app itself does not speak to passkeys, the relay's page does it in
    /// `passkeySignIn`. Which of the two rows appears was decided before, by `SignInState.offersPasskey` and
    /// `SignInState.passkeyNote`.
    ///
    /// - Parameter state: `SignInState`.
    /// - Returns: `some View`.
    @ViewBuilder private func passkeyRow(_ state: SignInState) -> some View {
        if state.offersPasskey {
            Button("Sign in with a passkey") { signInOnPage() }
                .disabled(state.isBusy)
        } else if let note = state.passkeyNote {
            FormNote(text: note)
        }
    }

    /// Draws Apple's button. It waits for the relay's nonce: Apple signs its hash into the identity token.
    ///
    /// `providerSection` draws it where the relay offers Apple. At the tap the first closure puts the hash of the
    /// waiting nonce into Apple's request, and when the sheet has closed the second one calls `appleFinished`.
    /// `refreshChallenge` has fetched the nonce before, so the sheet opens without asking the relay. The button is grey
    /// while there is no nonce and while another sign-in is on its way.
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
    /// The button of `appleButton` calls it when its sheet has closed. A token goes to `AppModel.signInWithApple`,
    /// together with the name and, for a new account, the invite code from `inviteForProvider`. Everything else goes to
    /// `AppModel.appleSignInFailed`, also a token that cannot be read. Both start a task and return at once, and the
    /// screen follows `AppModel.signIn` from there.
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

    /// Opens the system's web sign-in sheet: Google's page, or the relay's own.
    ///
    /// Closing the sheet is not an error: the model ends the attempt quietly on `CancellationError`.
    ///
    /// `continueWithGoogle` and `signInOnPage` hand it to the model, which calls it in the middle of its task, once it
    /// knows the address of the page. The call lasts as long as the sheet is open, and the app goes on running behind
    /// it. The sheet closes by itself when a page leads to an address with the given scheme. That address comes
    /// straight back here and not through `RootView` and `AppModel.handle`, and `GoogleSignIn.reply` or
    /// `PageSignIn.reply` checks it next.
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
    ///
    /// The Google button of `providerSection` calls it, and the keyboard goes first. `AppModel.signInWithGoogle` gets
    /// `openWebSheet` as a closure and opens the sheet only when the relay has given a nonce, so a moment passes
    /// between the tap and the page. Nothing waits here: the model does the rest in a task of its own.
    private func continueWithGoogle() {
        focus = nil
        model.signInWithGoogle(inviteCode: inviteForProvider) { url, scheme in
            try await openWebSheet(url, scheme)
        }
    }

    /// Signs in on the relay's page: that is where a passkey works, and where everyone can make an account.
    ///
    /// The first button of `pageSection` calls it, and so does the one in `passkeyRow`, because the page behind both is
    /// the same. `AppModel.signInOnPage` makes the address and opens it with the closure given here. This returns at
    /// once, so the buttons turn grey and the spinner appears while the sheet comes up.
    private func signInOnPage() {
        focus = nil
        model.signInOnPage { url, scheme in
            try await openWebSheet(url, scheme)
        }
    }

    /// The invite code for Apple and Google, which create an account at their first sign-in. Empty when signing in.
    ///
    /// `appleFinished` and `continueWithGoogle` send it along. If a new account needs a code and this is empty, the
    /// relay refuses, and the message on screen leads the user to Create account.
    private var inviteForProvider: String {
        mode == .createAccount ? inviteCode.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    // MARK: Email and password

    /// Draws the form of the mode: sign in, create an account, or reset the password.
    ///
    /// `body` draws it as the last of the forms, where the relay offers an email and a password. One form does for all
    /// three modes, so the email typed in one is still there in the next. The button and Go on the keyboard both end in
    /// `submit`, and `statusRows` says right above the button how the attempt goes. "Forgot password?" only changes the
    /// mode and sends nothing.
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
    ///
    /// `emailSection` puts them where the password stands otherwise. `fill` writes the code of a reset link into the
    /// first one, and Go in the second one calls `submit`.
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
    /// `pageSection`, `emailSection` and `providerSection` share it, and only one of them shows it at a time.
    /// `AppModel.attemptSignIn` sets both values when it starts, and again when an attempt fails; `refuse` writes an
    /// error without any attempt. The spinner also turns behind an open web sheet, because the attempt lasts until the
    /// relay has answered.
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
    ///
    /// `emailSection` writes it on the button that calls `submit`, so the button says what that call is going to do.
    private var submitTitle: String {
        if mode == .createAccount { return "Create account" }
        return mode == .resetPassword ? "Set the new password and sign in" : "Sign in"
    }

    /// The title of the form.
    ///
    /// `emailSection` puts it above the fields, where it tells the user which of the three forms is open.
    private var emailHeader: String {
        if mode == .createAccount { return "New account" }
        return mode == .resetPassword ? "Reset the password" : "Email and password"
    }

    /// The rule for a new password, or how to get a reset code and what the reset undoes.
    ///
    /// `emailSection` writes it below the form. In the reset form it names the command that prints, on the Mac, the
    /// code for the first of the `resetFields`.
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
    ///
    /// The button of `emailSection` calls it, and so does Go in a password field. By the mode it hands the fields to
    /// `AppModel.signUp`, `AppModel.resetPassword` or `AppModel.signInWithEmail`. Each of them looks at the fields
    /// first, lets `attemptSignIn` send its request, and leaves what went wrong in `signIn`, where `statusRows` finds
    /// it. Nothing is waited for here, and after a success `RootView` takes the whole screen away.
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
    /// `body` draws it below all the ways to sign in, once the relay has said what it offers.
    /// `SignInState.missingProvidersNote` knows whether there is anything to explain: where the relay's page offers
    /// Google to everyone, there is not. The text names the settings on the Mac; once they are set and the Python relay
    /// has started again, the relay lists Apple and Google and the buttons appear.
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
    ///
    /// `body` always draws it, also while the relay has not answered. For a saved relay, where there is no Cancel, it
    /// is the way out of this screen: `RelaysView` opens, and a tap on another relay there calls `AppModel.select`.
    private var otherSection: some View {
        Section {
            Button("Use another relay") { showRelays = true }
            TroubleConnecting(address: model.signIn?.relayURL.absoluteString ?? "")
        }
    }

    /// A relay this phone has not saved yet: Cancel goes back to where the user came from.
    ///
    /// `body` shows the Cancel button by it. For a saved relay there is none, because as a rule `showSignInIfSignedOut`
    /// would bring the same screen up again at once. The way out is in `otherSection` then.
    private var isNewRelay: Bool {
        guard let url = model.signIn?.relayURL else { return false }
        return model.relay(at: url) == nil
    }

    // MARK: What a link filled in

    /// What the last link filled in, as the model has it.
    ///
    /// `body` watches it and calls `fill` when it changes. `AppModel.reach` has put these values into `signIn`, from an
    /// invite link or a reset link. Nothing else of `signIn` is in it, so a spinner or an error never sets off `fill`.
    private var prefill: Prefill {
        guard let state = model.signIn else { return Prefill() }
        return Prefill(mode: state.mode, email: state.email, inviteCode: state.inviteCode, resetCode: state.resetCode)
    }

    /// Opens the form an invite or reset link asks for, with its code typed in.
    ///
    /// Done once per link (coming back from the list of relays must not undo the user's choice), and an empty value
    /// never erases what the user typed.
    ///
    /// `body` calls it when the screen appears and when `prefill` changes, for example because a second link comes in
    /// while the screen is open. Such a code belongs to an account of the relay itself, so the forms are opened too
    /// where the relay's page would stand alone. Nothing is sent here: the user looks at the fields and taps the
    /// button, and that calls `submit`.
    private func fill() {
        let filled = prefill
        guard filled != lastFill else { return }
        lastFill = filled
        mode = filled.mode
        if filled.mode != .signIn { usesOwnAccount = true }  // its code is for an account of the relay itself
        if !filled.email.isEmpty { email = filled.email }
        if !filled.inviteCode.isEmpty { inviteCode = filled.inviteCode }
        if !filled.resetCode.isEmpty { resetCode = filled.resetCode }
    }
}
