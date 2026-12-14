//  AppModel+Links.swift — the links that open the app: askrelay://pair?… (a pairing QR code) and
//  askrelay://account?… (an invite, a password reset, the one-time code of "Connect an iPhone").

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A link to a relay this phone has never used. Anyone can make such a link: the user is asked
/// first, with the host named, and nothing is sent until they say yes.
struct PendingLink: Equatable, Sendable {
    let link: RelayLink
    let host: String
    /// A one-time code lives two minutes from here, however long the question stays on screen.
    let openedAt: Date

    /// What the alert asks.
    var question: String {
        "Connect to \(host)? Only continue if this is your own relay."
    }
}

extension AppModel {
    /// Opens a link (`.onOpenURL`). One to a relay this phone does not know waits in `pendingLink` for the user's yes.
    ///
    /// The `askrelay://auth?…` links answer the web sign-in sheet, which receives them itself: here they are ignored.
    ///
    /// - Parameter url: `URL`, whatever iOS handed over.
    /// - Returns: `Task<Void, Never>`, ends when the link has done its work, at once when it was not opened.
    @discardableResult
    func handle(link url: URL) -> Task<Void, Never> {
        guard let link = RelayLink(url) else {
            if !url.absoluteString.lowercased().hasPrefix("askrelay://auth") { notice = .invalidLink }
            return Self.nothing
        }
        guard let relayURL = link.relayURL else { return Self.nothing }
        notice = nil
        let now = timing.now()
        guard relay(at: relayURL) != nil else {
            pendingLink = PendingLink(
                link: link, host: RelayAddress.host(of: relayURL) ?? relayURL.absoluteString, openedAt: now)
            return Self.nothing
        }
        return open(link, openedAt: now)
    }

    /// Opens the link of `pendingLink`: the user said yes.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the link has done its work.
    @discardableResult
    func confirmPendingLink() -> Task<Void, Never> {
        guard let pending = pendingLink else { return Self.nothing }
        pendingLink = nil
        return open(pending.link, openedAt: pending.openedAt)
    }

    /// Forgets the link: the user said no, and nothing was sent.
    func dismissPendingLink() {
        pendingLink = nil
    }

    /// Does what a link to a trusted relay asks for. This phone is a scanner from then on.
    ///
    /// - Parameters:
    ///   - link: `RelayLink`
    ///   - openedAt: `Date`, when the app got it: its one-time code lives two minutes from there.
    /// - Returns: `Task<Void, Never>`, ends when the relay is selected, or the first contact with it is over.
    private func open(_ link: RelayLink, openedAt: Date) -> Task<Void, Never> {
        switch link {
        case .pair(let url, let token, let name, let kind):
            // The link carries the token itself: nothing to ask the relay.
            var relay = relay(at: url) ?? RelayProfile(name: name, kind: kind, baseURL: url)
            relay.name = name
            relay.kind = kind
            relays.removeAll { $0.id == relay.id }
            relays.append(relay)
            setToken(token, for: relay.id)
            role = .scanner
            contactTask?.cancel()
            isConnecting = false
            pendingContact = nil
            return select(relay)
        case .invite(let url, let code):
            role = .scanner
            return contact(
                PendingContact(
                    relayURL: url, purpose: .signIn(mode: .createAccount, email: "", inviteCode: code, resetCode: ""),
                    startedAt: openedAt))
        case .reset(let url, let code, let email):
            role = .scanner
            return contact(
                PendingContact(
                    relayURL: url,
                    purpose: .signIn(mode: .resetPassword, email: email, inviteCode: "", resetCode: code),
                    startedAt: openedAt))
        case .appCode(let url, let code):
            role = .scanner
            return contact(PendingContact(relayURL: url, purpose: .appCode(code), startedAt: openedAt))
        case .authCode, .authDone:
            return Self.nothing
        }
    }
}
