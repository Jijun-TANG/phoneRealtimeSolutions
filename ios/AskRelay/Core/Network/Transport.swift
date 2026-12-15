//  Transport.swift — the seam between Core and the device: HTTP, the Keychain, what the app model
//  touches outside itself. Each protocol has a device implementation (Platform/) and a test fake:
//  that is what lets the app model be compiled and tested on Linux, without a simulator.

import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// HTTP as Core needs it: `URLSession` on a device, prepared replies in tests.
protocol HTTPTransport: Sendable {
    /// Sends a request and waits for the whole reply, whatever its status.
    ///
    /// Every call of `RelayClient` but the ask ends here, and so does the one request to Google's server in
    /// `AppModel.signInWithGoogle`. On a phone `URLSessionTransport` sends it over one shared session, whose
    /// connections stay open between two calls. In the tests `FakeTransport` gives a prepared reply. The status is not
    /// judged here: that is left to `RelayClient.send`.
    ///
    /// - Parameter request: `URLRequest`, complete: token, body, time limit.
    /// - Returns: `(Data, HTTPURLResponse)`, the body and its head.
    /// - Throws: `URLError` when no reply came, `RelayError.badResponse` when it was not HTTP.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Sends a request and hands its reply over line by line (SSE).
    ///
    /// The device implementation wraps URLSession.bytes(for:).lines, which drops empty lines (see `SSEParser`).
    ///
    /// Only `RelayClient.ask` uses it, because the answer has to be on screen before the reply has ended. It returns as
    /// soon as the head is there, so the caller knows the status before it reads a line. On a phone a small task of its
    /// own carries the lines into the stream. When the reader goes away, that task is cancelled and the request with
    /// it.
    ///
    /// - Parameter request: `URLRequest`, complete: token, body, time limit.
    /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the head, then the body as text lines while
    ///   it arrives.
    /// - Throws: `URLError` when no head came, `RelayError.badResponse` when it was not HTTP. An error after the head
    ///   ends the stream.
    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>)
}

/// The Keychain on a device, a dictionary in tests.
protocol SecretStore: Sendable {
    /// Reads a secret.
    ///
    /// `AppModel.init` reads the token of every saved relay with it, once at launch. After that the model works with
    /// the copy in `tokens` and does not ask again. Behind it stands `KeychainSecrets` on a phone, and `MemorySecrets`
    /// in the tests.
    ///
    /// - Parameter key: `String`. A relay's token is under `StoredState.tokenKey(for:)`.
    /// - Returns: `String?`, nil when nothing is stored under the key.
    func get(_ key: String) -> String?

    /// Stores a secret in place of an earlier one.
    ///
    /// Only `AppModel.setToken` calls it: after a pairing link, a sign-in or a new password. The copy in `tokens` is
    /// written in the same step, and that one is what the screens follow. On a phone the token is then in the Keychain
    /// and survives a restart.
    ///
    /// - Parameters:
    ///   - value: `String`, the secret.
    ///   - key: `String`, where `get` finds it.
    func set(_ value: String, for key: String)

    /// Forgets a secret.
    ///
    /// A relay that is removed or a sign-in that ends leads here, through `AppModel.setToken`. This forgets the token
    /// on the phone and nowhere else: the relay would still accept it, unless the account has ended it, for instance
    /// with `RelayClient.rotateToken`.
    ///
    /// - Parameter key: `String`, where it was stored. Nothing under it is no error.
    func delete(_ key: String)
}

/// Everything AppModel touches outside itself.
struct AppEnvironment {
    var transport: any HTTPTransport
    var secrets: any SecretStore
    var defaults: UserDefaults
    var deviceLabel: String
    var speak: @MainActor (String) -> Void
}

/// Whether an error is only a cancelled task.
///
/// A cancelled task surfaces as either of these two. Neither is a failure: every `catch` in Core asks this first, so a
/// cancel is never retried and never shown as an error.
///
/// The two come from different places: Swift throws the first when a cancelled task waits or checks for a cancel, and
/// `URLSession` the second when its request was broken off. In `AppModel` such an error ends the work without a word,
/// because something newer has taken over or the user has closed a sheet. `RelayClient.ask` asks this before it tries
/// again, for a broken-off request looks like a network error otherwise.
///
/// - Parameter error: `any Error`, what was caught.
/// - Returns: `Bool`
func isCancellation(_ error: any Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}
