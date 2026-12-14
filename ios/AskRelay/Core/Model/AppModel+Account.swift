//  AppModel+Account.swift — the signed-in account: its name, its password, signing out, deleting it.
//  Passkeys are added and removed on the relay's page (`practicePageURL`), not here.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

extension AppModel {
    /// Fetches the account (`GET /v1/me`): when Settings appears, and on a pull to refresh.
    ///
    /// A relay without accounts (404 / 405) has none to show. An account that arrives after a change of relay is
    /// dropped.
    ///
    /// - Returns: `Task<Void, Never>`, ends when `account` is up to date, or the failure on the banner.
    @discardableResult
    func refreshAccount() -> Task<Void, Never> {
        let relayID = activeRelay?.id
        return Task {
            do {
                let fetched = try await authorized { try await $0.me() }
                if relayID == activeRelay?.id { account = fetched }
            } catch {
                if isCancellation(error) { return }
                if [404, 405].contains((error as? RelayError)?.status ?? 0) {
                    if relayID == activeRelay?.id { account = nil }
                } else {
                    failed(error)
                }
            }
        }
    }

    /// Changes the user's name. One the relay would refuse is refused here, without a request.
    ///
    /// - Parameter name: `String`, as typed.
    /// - Returns: `Task<Void, Never>`, ends when `account` has the new name, or the banner the reason.
    @discardableResult
    func rename(to name: String) -> Task<Void, Never> {
        notice = nil
        guard let name = SignInRules.name(name) else {
            notice = .refused(.invalidName)
            return Self.nothing
        }
        return Task {
            do {
                account = try await authorized { try await $0.rename(to: name) }
            } catch {
                if isCancellation(error) { return }
                failed(error)
            }
        }
    }

    /// Changes the password. The relay answers with a new token and every other device is signed out: this phone keeps
    /// the new one.
    ///
    /// - Parameters:
    ///   - current: `String`
    ///   - new: `String`, checked here first, see `SignInRules.passwordProblem`.
    /// - Returns: `Task<Void, Never>`, ends when the new token is stored, or the refusal on the banner.
    @discardableResult
    func changePassword(current: String, new: String) -> Task<Void, Never> {
        notice = nil
        if let problem = Self.problem(with: new, email: account?.email) {
            notice = .refused(problem)
            return Self.nothing
        }
        guard let relay = activeRelay else { return Self.nothing }
        return Task {
            do {
                let result = try await authorized { try await $0.changePassword(current: current, new: new) }
                setToken(result.token, for: relay.id)
                account = result.account
            } catch {
                if isCancellation(error) { return }
                failed(error)
            }
        }
    }

    /// Signs out on this iPhone only: the token is forgotten, the relay stays in the list. The open session is ended
    /// on the relay.
    func signOut() {
        guard let relay = activeRelay else { return }
        notice = nil
        if let client, let sessionID { Task { await client.endSession(sessionID) } }
        endSignIn(on: relay)
    }

    /// Signs out on every device.
    ///
    /// The relay makes every token of the account invalid (it answers with a new one, which is not kept), then this
    /// phone forgets its own.
    ///
    /// - Returns: `Task<Void, Never>`, ends on the sign-in screen, or with the failure on the banner.
    @discardableResult
    func signOutEverywhere() -> Task<Void, Never> {
        notice = nil
        guard let relay = activeRelay else { return Self.nothing }
        return Task {
            do {
                _ = try await authorized { try await $0.rotateToken() }
                endSignIn(on: relay)
            } catch {
                if isCancellation(error) { return }
                failed(error)
            }
        }
    }

    /// Deletes the account: its sessions, questions and photos go on the relay, then the relay and its token leave this
    /// phone.
    ///
    /// - Parameter currentPassword: `String`, needed by an account that has one (`account.hasPassword`), else empty.
    /// - Returns: `Task<Void, Never>`, ends when all that is done, or the refusal is on the banner.
    @discardableResult
    func deleteAccount(currentPassword: String = "") -> Task<Void, Never> {
        notice = nil
        guard let relay = activeRelay else { return Self.nothing }
        return Task {
            do {
                try await authorized {
                    try await $0.deleteAccount(currentPassword: currentPassword.isEmpty ? nil : currentPassword)
                }
                remove(relay)
            } catch {
                if isCancellation(error) { return }
                failed(error)
            }
        }
    }
}
