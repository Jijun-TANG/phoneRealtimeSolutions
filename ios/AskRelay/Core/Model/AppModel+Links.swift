//  AppModel+Links.swift — the links that open the app: askrelay://pair?… (a pairing QR code) and
//  askrelay://account?… (an invite, a password reset, the one-time code of "Connect an iPhone").

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A link that waits for the user's yes: one to a relay this phone has never used, or one that would sign it in to a
/// known relay as somebody else. Anyone can make such a link: the host is named, and nothing is sent before the yes.
struct PendingLink: Equatable, Sendable {
    let link: RelayLink
    let host: String
    /// A one-time code lives two minutes from here, however long the question stays on screen.
    let openedAt: Date
    /// The phone is signed in to this relay already, and the link would put it in another account.
    var otherAccount = false

    /// The title of the alert.
    ///
    /// `RootView` puts it at the top of the alert, above `question`. `AppModel.handle` chose between the two titles
    /// when it set `otherAccount`.
    var title: String {
        otherAccount ? "Another account" : "New relay"
    }

    /// What the alert asks.
    ///
    /// The alert of `RootView` shows it above Continue and Cancel. `AppModel.handle` has read the host out of the link,
    /// so the user sees where the phone would connect before a single request is made.
    var question: String {
        otherAccount
            ? "This link signs this iPhone in to \(host) as another account, and your next questions go there. Only continue if you asked for it."
            : "Connect to \(host)? Only continue if this is your own relay."
    }
}

extension AppModel {
    /// Opens a link (`.onOpenURL`). One to a relay this phone does not know, or to another account of one it knows,
    /// waits in `pendingLink` for the user's yes.
    ///
    /// The `askrelay://auth?…` links answer the web sign-in sheet, which receives them itself: here they are ignored.
    ///
    /// `RootView` passes on every link that iOS opens the app with, most often after the Camera app has read a QR code.
    /// `RelayLink` reads the whole link before anything in it is believed. For a relay that is saved already, `open`
    /// goes to work at once, unless `changesAccount` finds that the link would sign the phone in as somebody else. Such
    /// a link waits for the alert of `RootView` like one to an unknown relay, and nothing more happens until
    /// `confirmPendingLink` or `dismissPendingLink` is called.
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
        let host = RelayAddress.host(of: relayURL) ?? relayURL.absoluteString
        guard let known = relay(at: relayURL) else {
            pendingLink = PendingLink(link: link, host: host, openedAt: now)
            return Self.nothing
        }
        if changesAccount(link, on: known) {
            pendingLink = PendingLink(link: link, host: host, openedAt: now, otherAccount: true)
            return Self.nothing
        }
        return open(link, openedAt: now)
    }

    /// Whether a link would sign this phone in to a known relay as somebody else than the one signed in there now.
    ///
    /// A token begins with its user (`<user id>.<signature>`): a new pairing of the same user changes nobody's account.
    /// The code of a QR names its user only once it is exchanged.
    ///
    /// `handle` asks this only for a relay that is saved already, just before it would open the link without a
    /// question. A new pairing link of the same user, printed by `app.pair` after `--revoke` for instance, still opens
    /// at once. An invite or a reset link only fills in a form, where the user decides anyway, so it never counts.
    /// Everything runs on the main actor and reads `tokens` as they are at that moment, so the answer cannot change
    /// before `handle` has acted on it.
    ///
    /// - Parameters:
    ///   - link: `RelayLink`
    ///   - relay: `RelayProfile`, the relay it leads to.
    /// - Returns: `Bool`, false when nobody is signed in there.
    private func changesAccount(_ link: RelayLink, on relay: RelayProfile) -> Bool {
        guard let current = tokens[relay.id] else { return false }
        switch link {
        case .pair(_, let token, _, _): return token.prefix { $0 != "." } != current.prefix { $0 != "." }
        case .appCode: return true
        default: return false
        }
    }

    /// Opens the link of `pendingLink`: the user said yes.
    ///
    /// The Continue button in the alert of `RootView` calls it, some time after `handle` has put the link there. The
    /// link is taken out first, so a second tap finds nothing to open. `open` is also told when the link came in,
    /// because the two minutes of its code went on while the question was on screen.
    ///
    /// - Returns: `Task<Void, Never>`, ends when the link has done its work.
    @discardableResult
    func confirmPendingLink() -> Task<Void, Never> {
        guard let pending = pendingLink else { return Self.nothing }
        pendingLink = nil
        return open(pending.link, openedAt: pending.openedAt)
    }

    /// Forgets the link: the user said no, and nothing was sent.
    ///
    /// The Cancel button in the alert of `RootView` calls it. The alert closes because `pendingLink` is empty. Nothing
    /// else has to be undone: `handle` had saved neither a relay nor a token.
    func dismissPendingLink() {
        pendingLink = nil
    }

    /// Does what a link to a trusted relay asks for. This phone is a scanner from then on.
    ///
    /// A link to a relay the phone knows comes straight from `handle`, one to a new relay from `confirmPendingLink`
    /// after the user's yes. A pairing link brings its token along: `setToken` stores it, and `select` opens the
    /// session. An invite, a reset or a one-time code needs an answer from the relay first, so it goes to `contact`,
    /// which tries in a task of its own. A pairing link cancels such a task when one is still running, because the
    /// question is settled then.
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
