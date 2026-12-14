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
    /// - Parameter request: `URLRequest`, complete: token, body, time limit.
    /// - Returns: `(Data, HTTPURLResponse)`, the body and its head.
    /// - Throws: `URLError` when no reply came, `RelayError.badResponse` when it was not HTTP.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)

    /// Sends a request and hands its reply over line by line (SSE).
    ///
    /// The device implementation wraps URLSession.bytes(for:).lines, which drops empty lines (see `SSEParser`).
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
    /// - Parameter key: `String`. A relay's token is under `StoredState.tokenKey(for:)`.
    /// - Returns: `String?`, nil when nothing is stored under the key.
    func get(_ key: String) -> String?

    /// Stores a secret in place of an earlier one.
    ///
    /// - Parameters:
    ///   - value: `String`, the secret.
    ///   - key: `String`, where `get` finds it.
    func set(_ value: String, for key: String)

    /// Forgets a secret.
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
/// - Parameter error: `any Error`, what was caught.
/// - Returns: `Bool`
func isCancellation(_ error: any Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}
