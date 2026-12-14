//  AppModel+FirstContact.swift — reaching a relay for the first time, from a typed address or a link's
//  one-time code: kept and tried again, because iOS may fail the first request while it asks the user.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The first request to a relay, not answered yet. iOS shows its local-network alert at the app's
/// first request to a local address and can fail that request before the user has answered, and
/// nothing tells the app the answer: so the attempt is kept (the typed address, or a link's
/// one-time code, in memory only) and tried again.
struct PendingContact: Equatable, Sendable {
    /// What to do once the relay answers.
    enum Purpose: Equatable, Sendable {
        /// Open the sign-in screen for this relay, with what a link filled in.
        case signIn(mode: SignInMode, email: String, inviteCode: String, resetCode: String)
        /// Exchange the one-time code of a QR for a token.
        case appCode(String)
    }

    /// How long the model retries by itself, and how long a link's code is kept: the code's own life.
    static let lifetime: TimeInterval = 120

    var relayURL: URL
    var purpose: Purpose
    var startedAt: Date
    var hasFailed = false
    var retriedOnActive = false

    /// Whether it holds a one-time code, worth nothing after `lifetime`.
    var carriesCode: Bool {
        if case .appCode = purpose { true } else { false }
    }
}

extension AppModel {
    /// Goes from a typed address to the relay's sign-in screen: Continue on the welcome screen, or "Add a relay".
    ///
    /// A relay the phone is already signed in to is selected instead.
    ///
    /// - Parameter address: `String`, as typed, see `RelayAddress.typed`.
    /// - Returns: `Task<Void, Never>`, ends when the sign-in screen is up, or the reason on the banner.
    @discardableResult
    func connect(to address: String) -> Task<Void, Never> {
        notice = nil
        guard let url = RelayAddress.typed(address) else {
            notice = .invalidAddress
            return Self.nothing
        }
        if let known = relay(at: url), hasToken(known) { return select(known) }  // already signed in there
        return contact(
            PendingContact(
                relayURL: url, purpose: .signIn(mode: .signIn, email: "", inviteCode: "", resetCode: ""),
                startedAt: timing.now()))
    }

    /// Whether the notice gets a Retry button: an address or a code still waits for its relay.
    var canRetryContact: Bool {
        pendingContact != nil
    }

    /// Tries the pending address or code once more: Retry on the notice.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the relay answered, or the reason is on the banner again.
    @discardableResult
    func retryContact() -> Task<Void, Never> {
        guard let pending = pendingContact else { return Self.nothing }
        notice = nil
        return contact(pending, automaticRetry: false)
    }

    /// Catches up when the scene is active again, the moment iOS's local-network alert closes.
    ///
    /// A first contact that failed is tried once more within its `lifetime`, and a code older than that is dropped. The
    /// sign-in screen gets a fresh Apple nonce.
    ///
    /// - Returns: `Task<Void, Never>`, ends with that attempt or that nonce.
    @discardableResult
    func sceneBecameActive() -> Task<Void, Never> {
        if var pending = pendingContact {
            if !isFresh(pending) {
                if pending.carriesCode { expireCode() }
            } else if pending.hasFailed, !pending.retriedOnActive {
                pending.retriedOnActive = true
                return contact(pending, automaticRetry: false)
            }
            return Self.nothing
        }
        guard signIn != nil else { return Self.nothing }
        return Task { await refreshChallenge(force: true) }
    }

    /// Starts a first contact, in place of the one still running.
    ///
    /// - Parameters:
    ///   - pending: `PendingContact`, kept until its relay answers.
    ///   - automaticRetry: `Bool`, whether a local address gets its one further try without the user.
    /// - Returns: `Task<Void, Never>`, ends when the relay answered or the tries are used up.
    func contact(_ pending: PendingContact, automaticRetry: Bool = true) -> Task<Void, Never> {
        contactTask?.cancel()
        pendingContact = pending
        isConnecting = true
        let task = Task {
            await attemptContact(automaticRetry: automaticRetry)
            if !Task.isCancelled { isConnecting = false }  // a newer attempt owns the flag otherwise
        }
        contactTask = task
        return task
    }

    /// Drops a code that waited longer than it lives, and says so.
    private func expireCode() {
        pendingContact = nil
        notice = .codeExpired
    }

    /// Tries the pending contact until its relay answers or the tries are used up.
    ///
    /// - Parameter automaticRetry: `Bool`, two tries instead of one.
    private func attemptContact(automaticRetry: Bool) async {
        var triesLeft = automaticRetry ? 2 : 1
        while let pending = pendingContact, triesLeft > 0 {
            triesLeft -= 1
            if pending.carriesCode, !isFresh(pending) { return expireCode() }
            do {
                return try await reach(pending)
            } catch {
                if isCancellation(error) { return }
                guard let failure = error as? URLError else { return }  // `reach` has said everything else itself
                pendingContact?.hasFailed = true
                notice = .unreachable(pending.relayURL, failure)
                // No Wi-Fi and "the alert is still on screen" look the same: one more try, a little later.
                guard triesLeft > 0, RelayAddress.isLocal(pending.relayURL), isFresh(pending),
                    (try? await Task.sleep(for: timing.firstContactRetry)) != nil
                else { return }
            }
        }
    }

    /// Makes one attempt and shows what came of it: the sign-in screen, a finished sign-in, or a notice.
    ///
    /// - Parameter pending: `PendingContact`
    /// - Throws: `URLError` when the relay could not be reached, or a cancel. Every other outcome is shown here.
    private func reach(_ pending: PendingContact) async throws {
        switch pending.purpose {
        case .signIn(let mode, let email, let inviteCode, let resetCode):
            let found: (url: URL, health: Health)
            do {
                found = try await greet(pending.relayURL)
            } catch {
                if isCancellation(error) || error is URLError { throw error }
                pendingContact = nil  // something answered, and it is not a relay: nothing to retry
                notice = .notARelay(host: RelayAddress.host(of: pending.relayURL) ?? pending.relayURL.absoluteString)
                return
            }
            var state = SignInState(relayURL: found.url, name: found.health.name, kind: found.health.kind)
            if state.name.isEmpty { state.name = state.host }
            do {
                state.config = try await RelayClient(baseURL: found.url, token: nil, transport: environment.transport)
                    .authConfig()
            } catch {
                if isCancellation(error) || error is URLError { throw error }
                // 401 / 404 / 405: a relay without accounts. Anything else (the front door's 502 while
                // the Python relay is down, a body that is not the contract) is not "pairing only".
                guard [401, 404, 405].contains((error as? RelayError)?.status ?? 0) else {
                    notice = .accountServiceDown
                    return
                }
                state.pairingOnly = true
            }
            state.mode = mode
            state.email = email
            state.inviteCode = inviteCode
            state.resetCode = resetCode
            signIn = state
            pendingContact = nil
            notice = nil
            await refreshChallenge(force: true)

        case .appCode(let code):
            let client = RelayClient(baseURL: pending.relayURL, token: nil, transport: environment.transport)
            let result: AuthResult
            do {
                result = try await client.exchange(code: code)
            } catch {
                if isCancellation(error) || error is URLError { throw error }  // not answered: the code stays
                if case .api(_, let reason, _, _)? = error as? RelayError {
                    pendingContact = nil  // the relay has looked at the code: it is spent
                    notice = reason == "code_invalid" ? .codeExpired : .refused(SignInError(error))
                } else {
                    notice = .accountServiceDown  // the front door answered for it: the code is still good
                }
                return
            }
            let health = try? await client.health().health
            let host = RelayAddress.host(of: pending.relayURL) ?? pending.relayURL.absoluteString
            await finishSignIn(result, at: pending.relayURL, name: health?.name ?? host, kind: health?.kind ?? "mac")
        }
    }

    /// Asks who answers at an address (`GET /healthz`).
    ///
    /// A bare name that is not found ("my-mac") is tried once more as "my-mac.local": what `scutil --get LocalHostName`
    /// prints lacks the suffix.
    ///
    /// - Parameter url: `URL`, the relay's base URL.
    /// - Returns: `(url: URL, health: Health)`, the address that answered, and who.
    /// - Throws: `URLError` about the address that was typed, or `RelayError` when something answered that is no relay.
    private func greet(_ url: URL) async throws -> (url: URL, health: Health) {
        do {
            return (
                url, try await RelayClient(baseURL: url, token: nil, transport: environment.transport).health().health
            )
        } catch {
            guard !isCancellation(error), let failure = error as? URLError,
                failure.code == .cannotFindHost || failure.code == .dnsLookupFailed,
                let local = RelayAddress.withLocalSuffix(url)
            else { throw error }
            do {
                return (
                    local,
                    try await RelayClient(baseURL: local, token: nil, transport: environment.transport).health().health
                )
            } catch let second {
                if isCancellation(second) { throw second }
                throw second is URLError ? error : second  // the notice names what was typed
            }
        }
    }

    /// Whether a contact is young enough to be tried again: its `lifetime` is not over.
    ///
    /// - Parameter pending: `PendingContact`
    /// - Returns: `Bool`
    private func isFresh(_ pending: PendingContact) -> Bool {
        timing.now().timeIntervalSince(pending.startedAt) < PendingContact.lifetime
    }
}
