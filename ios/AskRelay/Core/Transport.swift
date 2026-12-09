//  Transport.swift — the seam between Core and the device: HTTP, the Keychain, what the app model
//  touches outside itself. Each protocol has a device implementation (Platform/) and a test fake:
//  that is what lets the app model be compiled and tested on Linux, without a simulator.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// The response head, then the body as text lines (SSE). The device implementation wraps
    /// URLSession.bytes(for:).lines, which drops empty lines (see SSEParser).
    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>)
}

/// The Keychain on a device, a dictionary in tests.
protocol SecretStore: Sendable {
    func get(_ key: String) -> String?
    func set(_ value: String, for key: String)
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

/// A cancelled task surfaces as either of these. Neither is a failure: every `catch` in Core asks
/// this first, so a cancel is never retried and never shown as an error.
func isCancellation(_ error: any Error) -> Bool {
    error is CancellationError || (error as? URLError)?.code == .cancelled
}
