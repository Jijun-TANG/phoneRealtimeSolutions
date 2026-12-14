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
                passkeySection(account)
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
    private var relayName: String {
        model.activeRelay?.name ?? "this relay"
    }

    // MARK: Name and methods

    /// Draws the name, which can be changed here, the email and the ways to sign in.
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
            LabeledContent("Sign-in methods", value: methods(of: account))
        } header: {
            Text("Account")
        }
    }

    /// Lists the ways this account can sign in.
    ///
    /// - Parameter account: `Account`.
    /// - Returns: `String`, "Password, Google"; one with none was paired with a QR code.
    private func methods(of account: Account) -> String {
        account.methods.isEmpty ? "Pairing QR code" : account.methods.map(\.capitalized).joined(separator: ", ")
    }

    /// Sends the name as typed. The model says in its notice what is wrong with one it refuses.
    private func rename() {
        model.rename(to: name)
    }

    // MARK: Passkeys

    /// Lists the passkeys, with the way to the page where they are added and removed.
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
        } else if account.email != nil {
            Section("Password") {
                FormNote(text: SignInError.noPassword.text)
            }
        }
    }

    /// Sends the two passwords and empties their fields when the relay took the new one.
    ///
    /// The model says what went wrong in its notice; a call that went through leaves none.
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
    private var signOutQuestion: String {
        if model.account?.methods.isEmpty == false {
            "Sign out of \(relayName) on this iPhone? To come back you need your password, a passkey or a new QR code."
        } else {
            "Sign out of \(relayName) on this iPhone? To come back you need a new pairing QR code from the Mac."
        }
    }

    /// Asked before every device is signed out.
    private var signOutEverywhereQuestion: String {
        "Sign out of \(relayName) on every device, this iPhone included? Each device then signs in again."
    }

    // MARK: Delete

    /// Draws what deletes the account: its password when it has one, the button, and a last question.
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
