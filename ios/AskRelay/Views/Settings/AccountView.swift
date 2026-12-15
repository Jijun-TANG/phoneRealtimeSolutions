//  AccountView.swift — the signed-in account: name, sign-in methods, passkeys (read only),
//  change the password, sign out, delete the account.

import SwiftUI

/// The account of the active relay, or signing out of one without accounts.
struct AccountView: View {
    @Bindable var model: AppModel
    @State private var name = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var deletePassword = ""
    @State private var isChangingPassword = false
    @State private var passwordChanged = false
    @State private var askSignOut = false
    @State private var askSignOutEverywhere = false
    @State private var askDelete = false

    var body: some View {
        Form {
            if let account = model.account {
                profileSection(account)
                if !account.signsInOnline { passkeySection(account) }
                passwordSection(account)
            } else {
                Section {
                    Text("This relay has no accounts: this iPhone is paired with it.")
                }
            }
            signOutSection
            if let account = model.account {
                deleteSection(account)
            }
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onAppear { name = model.account?.name ?? "" }
        .onChange(of: model.account?.name) { _, stored in name = stored ?? "" }
        .refreshable { await model.refreshAccount().value }
    }

    /// The relay's name in the questions about signing out.
    ///
    /// `signOutQuestion` and `signOutEverywhereQuestion` put it into their sentences, so that a user with several
    /// relays sees which one is meant. It is the active relay, the one this whole screen is about.
    private var relayName: String {
        model.activeRelay?.name ?? "this relay"
    }

    // MARK: Name and methods

    /// Draws the name, which can be changed here, the email and the ways to sign in.
    ///
    /// `body` shows it first, above `passkeySection`. The account came with the sign-in, or from
    /// `AppModel.refreshAccount` when the Settings tab appeared. The field works on a copy of the name, and "Save the
    /// name" is there only while that copy differs from the account. After `rename` the relay's answer replaces
    /// `AppModel.account`: `body` copies the new name into the field, and the button goes.
    ///
    /// - Parameter account: `Account`.
    /// - Returns: `some View`.
    private func profileSection(_ account: Account) -> some View {
        Section {
            TextField("Name", text: $name)
                .textContentType(.name)
                .submitLabel(.done)
                .onSubmit { rename() }
            if name.trimmingCharacters(in: .whitespacesAndNewlines) != account.name {
                Button("Save the name") { rename() }
            }
            LabeledContent("Email", value: account.email ?? "none")
            LabeledContent("Sign-in methods", value: account.methodsText)
        } header: {
            Text("Account")
        }
    }

    /// Sends the name as typed. The model says in its notice what is wrong with one it refuses.
    ///
    /// `profileSection` calls it from "Save the name" and from Done on the keyboard. `AppModel.rename` checks the name
    /// and sends it with `PATCH /v1/me`. The relay answers with the whole account, so this screen and the row in
    /// `SettingsView` show the new name without asking again.
    private func rename() {
        model.rename(to: name)
    }

    // MARK: Passkeys

    /// Lists the passkeys, with the way to the page where they are added and removed.
    ///
    /// `body` shows it between `profileSection` and `passwordSection`, except for an account that signs in on the
    /// relay's page only: a passkey belongs to a password of the relay. A passkey is a sign-in without a password,
    /// confirmed with the face, the finger or the code of the device. The list comes with the account, and pulling the
    /// screen down fetches it again. The link opens Safari: `AppModel.practicePageURL` puts the phone's token into the
    /// address, so the user is signed in on that page already.
    ///
    /// - Parameter account: `Account`.
    /// - Returns: `some View`.
    private func passkeySection(_ account: Account) -> some View {
        Section {
            if account.passkeys.isEmpty {
                Text("No passkey yet.").foregroundStyle(Theme.soft)
            }
            ForEach(account.passkeys) { passkey in
                TwoLineRow(title: passkey.name, detail: dates(of: passkey))
            }
            if let url = model.practicePageURL {
                Link("Open the practice page", destination: url)
            }
        } header: {
            Text("Passkeys")
        } footer: {
            Text("Add or remove passkeys on the relay's page.")
        }
    }

    /// Writes when a passkey was added and last used.
    ///
    /// `passkeySection` calls it for each passkey, for the small second line of its `TwoLineRow`. The relay writes down
    /// the last use at each sign-in with that passkey, so one that has only been added has none yet. `Shown.date` gives
    /// both dates the form they have everywhere in the app.
    ///
    /// - Parameter passkey: `Passkey`.
    /// - Returns: `String`.
    private func dates(of passkey: Passkey) -> String {
        let added = "Added \(Shown.date(passkey.createdAt))"
        guard let used = passkey.lastUsedAt else { return added + " · never used" }
        return added + " · last used \(Shown.date(used))"
    }

    // MARK: Password

    /// Draws the form for a new password.
    ///
    /// An account with an email but no password gets a sentence in its place, one without an email nothing.
    ///
    /// `body` draws it under `passkeySection`. Its button calls `changePassword`, and it is grey while one of the
    /// fields is empty or a change is on its way. An account without a password on the relay gets a sentence in place
    /// of the form, from `Account.noPasswordNote`: a reset code made on the Mac, or the relay's page for who signs in
    /// with Google, Apple or a confirmed email. The app itself stores no password: what is typed stays in this screen
    /// until it is sent.
    ///
    /// - Parameter account: `Account`.
    /// - Returns: `some View`.
    @ViewBuilder private func passwordSection(_ account: Account) -> some View {
        if account.hasPassword {
            Section {
                SecureField("Current password", text: $currentPassword)
                    .textContentType(.password)
                SecureField("New password", text: $newPassword)
                    .textContentType(.newPassword)
                Button("Change the password") { changePassword() }
                    .disabled(currentPassword.isEmpty || newPassword.isEmpty || isChangingPassword)
                if isChangingPassword {
                    ProgressView()
                }
                if passwordChanged {
                    FormNote(text: "The password was changed.", kind: .done)
                }
            } header: {
                Text("Password")
            } footer: {
                Text(
                    "Use 8 characters or more, and not your email. Changing the password signs every other device out.")
            }
        } else if let note = account.noPasswordNote {
            Section("Password") {
                FormNote(text: note)
            }
        }
    }

    /// Sends the two passwords and empties their fields when the relay took the new one.
    ///
    /// The model says what went wrong in its notice; a call that went through leaves none.
    ///
    /// The button of `passwordSection` starts it. `AppModel.changePassword` checks the new password, sends both with
    /// `POST /v1/me/password`, and keeps the token that comes back, because the old one is worthless from then on. The
    /// task here waits for that to end and then looks at `AppModel.notice`. Meanwhile a spinner turns, and the grey
    /// button keeps a second change from starting.
    private func changePassword() {
        isChangingPassword = true
        passwordChanged = false
        Task {
            await model.changePassword(current: currentPassword, new: newPassword).value
            if model.notice == nil {
                currentPassword = ""
                newPassword = ""
                passwordChanged = true
            }
            isChangingPassword = false
        }
    }

    // MARK: Sign out

    /// Signing out, here or on every device. Each asks first.
    ///
    /// `body` shows it for every relay, also for one without accounts. A yes to the first question calls
    /// `AppModel.signOut`, which forgets the token at once and does not wait for the relay. A yes to the second calls
    /// `AppModel.signOutEverywhere`: the relay has to answer first, and the token here goes after that. Either way the
    /// active relay is left without a token, `AppModel.route` changes, and the sign-in screen takes the place of the
    /// tabs.
    private var signOutSection: some View {
        Section {
            Button("Sign out") { askSignOut = true }
                .confirmationDialog(signOutQuestion, isPresented: $askSignOut, titleVisibility: .visible) {
                    Button("Sign out", role: .destructive) { model.signOut() }
                    Button("Cancel", role: .cancel) {}
                }
            if model.account != nil {
                Button("Sign out everywhere") { askSignOutEverywhere = true }
                    .confirmationDialog(
                        signOutEverywhereQuestion, isPresented: $askSignOutEverywhere, titleVisibility: .visible
                    ) {
                        Button("Sign out everywhere", role: .destructive) { model.signOutEverywhere() }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        } footer: {
            Text("Sign out: this iPhone only. Sign out everywhere: every device of this account, this iPhone included.")
        }
    }

    /// Asked before signing out here: it says how to come back.
    ///
    /// An account with a way to sign in can come back by itself; a phone that was only paired needs a new code from the
    /// relay.
    ///
    /// It is the title of the first confirmation in `signOutSection`, and it depends on `Account.methods`: without a
    /// way to sign in of its own, an account needs a new QR code to come back. Nothing has happened yet when the user
    /// reads it: `AppModel.signOut` runs only after a yes.
    private var signOutQuestion: String {
        if model.account?.signsInOnline == true {
            "Sign out of \(relayName) on this iPhone? To come back you sign in again with Google, Apple or your email."
        } else if model.account?.methods.isEmpty == false {
            "Sign out of \(relayName) on this iPhone? To come back you need your password, a passkey or a new QR code."
        } else {
            "Sign out of \(relayName) on this iPhone? To come back you need a new pairing QR code from the Mac."
        }
    }

    /// Asked before every device is signed out.
    ///
    /// `signOutSection` asks it when "Sign out everywhere" is tapped, a button that only an account has. After a yes,
    /// `AppModel.signOutEverywhere` has the relay make every token of the account invalid.
    private var signOutEverywhereQuestion: String {
        "Sign out of \(relayName) on every device, this iPhone included? Each device then signs in again."
    }

    // MARK: Delete

    /// Draws what deletes the account: its password when it has one, the button, and a last question.
    ///
    /// `body` puts it at the very end, and only for an account. The first tap opens the question, the second one calls
    /// `AppModel.deleteAccount` with the password from the field above. When the relay has deleted everything,
    /// `AppModel.remove` takes that relay off this phone, and the app goes on with the first one that is left, or with
    /// the welcome screen when there is none. With a wrong password nothing is deleted, and the banner says so.
    ///
    /// - Parameter account: `Account`.
    /// - Returns: `some View`.
    private func deleteSection(_ account: Account) -> some View {
        Section {
            if account.hasPassword {
                SecureField("Current password", text: $deletePassword)
                    .textContentType(.password)
            }
            Button("Delete the account", role: .destructive) { askDelete = true }
                .disabled(account.hasPassword && deletePassword.isEmpty)
                .confirmationDialog("Delete this account for good?", isPresented: $askDelete, titleVisibility: .visible)
            {
                Button("Delete the account", role: .destructive) {
                    model.deleteAccount(currentPassword: deletePassword)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "Its sessions, questions and photos are deleted on the relay, and the relay is removed from this iPhone. This cannot be undone."
                )
            }
        } header: {
            Text("Delete the account")
        } footer: {
            Text("Deletes the account with its sessions, questions and photos on the relay.")
        }
    }
}
