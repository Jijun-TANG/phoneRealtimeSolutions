//  AppModel+RefusedToken.swift — the one rule for a 401, around every call with a token: ask the relay
//  whether the token is still good, and only then send the call again or sign this phone out.

import Foundation

/// A failure the model has already told the user about (or that needs no words): whoever catches
/// it stays quiet.
struct AlreadyNoticed: Error, Sendable {}

extension AppModel {
    /// What `GET /v1/me` says about a token some call was refused with.
    private enum TokenVerdict {
        case good  // 200: the relay is catching up (a new token, a row it had cached)
        case ended  // 401, or 404 / 405 from a relay without accounts: the 401 was right
        case unknown  // anything else: nothing is known, nothing is removed
    }

    /// Asks the relay about a token some call was refused with.
    ///
    /// This is the question `confirmToken` asks after some other call has come back with a 401. It makes a client with
    /// the refused token itself, because the phone may hold a newer one by now. On the Mac an ask is refused by the
    /// Rust relay, while `RelayClient.me` is answered by the Python relay: so a second program is heard before a phone
    /// is signed out.
    ///
    /// - Parameters:
    ///   - relay: `RelayProfile`
    ///   - token: `String`, the refused one.
    /// - Returns: `TokenVerdict`
    /// - Throws: `CancellationError` or a cancelled `URLError`, nothing else: every other failure is a verdict.
    private func verdict(on relay: RelayProfile, token: String) async throws -> TokenVerdict {
        do {
            _ = try await RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport).me()
            return .good
        } catch {
            if isCancellation(error) { throw error }
            switch (error as? RelayError)?.status {
            case 401, 404, 405: return .ended
            default: return .unknown  // 502, any 5xx, 429, a body that is not JSON, no answer at all
            }
        }
    }

    /// Decides what a 401 from an authenticated call means.
    ///
    /// Returns, after a pause, when the token is good and the call is worth sending once more; otherwise says what
    /// happened and throws. Only a 401, 404 or 405 answer to `GET /v1/me` ever removes a token.
    ///
    /// An ask gets here from `run`, and a call that went through `authorized` from there, each of them at most once.
    /// `verdict` asks the relay, and this draws the conclusion. When the sign-in is over, `endSignIn` removes the token
    /// and the sign-in screen appears. Two calls can be refused at the same moment: the first signs the phone out, and
    /// the second then finds that the refused token is no longer the stored one, and leaves everything alone.
    ///
    /// - Parameters:
    ///   - token: `String`, the one the refused call carried.
    ///   - relay: `RelayProfile`, the one that refused it.
    /// - Throws: `AlreadyNoticed` when the sign-in is over or could not be confirmed, or a cancel.
    func confirmToken(_ token: String, on relay: RelayProfile) async throws {
        switch try await verdict(on: relay, token: token) {
        case .good:
            try await Task.sleep(for: timing.tokenCheckPause)
        case .ended:
            if tokens[relay.id] == token {  // not when the user has signed in again meanwhile
                endSignIn(on: relay)
                notice = .signedOut(relay: relay.name)
            }
            throw AlreadyNoticed()
        case .unknown:
            notice = .signInUnconfirmed
            throw AlreadyNoticed()
        }
    }

    /// Makes one call to the active relay with its token, under the 401 rule.
    ///
    /// A 401 is checked with `GET /v1/me`; when that says the token is good the call is sent once more after a pause.
    ///
    /// Everything about the account and the history goes through here, and so do the session in `prepare` and the
    /// photos in `resendPhotos`. An ask that is on screen follows the same rule inside `run`. The relay and its token
    /// are read once, at the start, so the second try goes to the same relay even if the user has chosen another one
    /// meanwhile. In direct mode that relay is `RelayProfile.direct`, whose token `token(of:)` always gives, and
    /// `DirectTransport` answers the call inside the app. The call is started on the main actor, where the screens
    /// live, and that is free again while the relay works. Between the two tries stands `confirmToken`, and it alone
    /// decides whether there is a second one.
    ///
    /// - Parameter call: `@MainActor (RelayClient) async throws -> T`, the request. It may run twice.
    /// - Returns: `T`, what the call returned.
    /// - Throws: `AlreadyNoticed` when the banner has the reason (no relay, or a 401 that stands or could not be
    ///   checked), else what the call threw.
    func authorized<T: Sendable>(_ call: @MainActor (RelayClient) async throws -> T) async throws -> T {
        guard let relay = activeRelay, let token = token(of: relay) else {
            notice = .noRelay
            throw AlreadyNoticed()
        }
        let client = RelayClient(baseURL: relay.baseURL, token: token, transport: environment.transport)
        do {
            return try await call(client)
        } catch {
            guard !isCancellation(error), (error as? RelayError)?.status == 401 else { throw error }
        }
        try await confirmToken(token, on: relay)
        do {
            return try await call(client)
        } catch {
            guard !isCancellation(error), (error as? RelayError)?.status == 401 else { throw error }
            notice = .stillRefused
            throw AlreadyNoticed()
        }
    }

    /// Puts a failed account call on the banner. A 5xx without a `code` is the front door answering for a Python relay
    /// that is not running.
    ///
    /// `refreshAccount`, `rename`, `changePassword`, `signOutEverywhere` and `deleteAccount` end here when their call
    /// has thrown something. `Notice.init` finds the words for every case that is not decided here. The history has its
    /// own way for the same errors, `historyNotice`, because it shows them in its lists.
    ///
    /// - Parameter error: `any Error`, what the call threw. A cancel and `AlreadyNoticed` need no words.
    func failed(_ error: any Error) {
        if isCancellation(error) || error is AlreadyNoticed { return }
        if case .http(let status, _)? = error as? RelayError, status >= 500 {
            notice = .accountServiceDown
        } else {
            notice = Notice(error)
        }
    }
}
