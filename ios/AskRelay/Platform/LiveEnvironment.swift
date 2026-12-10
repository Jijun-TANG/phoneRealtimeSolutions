//  LiveEnvironment.swift — the device side of Core's seam: URLSession, the Keychain, the speaker.
//  Core/Transport.swift declares the protocols; the tests use fakes in their place.

import Foundation
import UIKit

struct KeychainSecrets: SecretStore {
    func get(_ key: String) -> String? { Keychain.get(key) }
    func set(_ value: String, for key: String) { Keychain.set(value, for: key) }
    func delete(_ key: String) { Keychain.delete(key) }
}

struct URLSessionTransport: HTTPTransport {
    /// One shared session: connections to the relay stay open between asks.
    /// `waitsForConnectivity` stays false: an ask must fail fast. The first-contact rule of the app
    /// model (retry once, and again when the scene is active) is what covers iOS's local-network alert.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        return (data, http)
    }

    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await Self.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: String.self)
        let task = Task {
            do {
                for try await line in bytes.lines { continuation.yield(line) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return (http, stream)
    }
}

extension AppEnvironment {
    @MainActor static func live() -> AppEnvironment {
        let speaker = Speaker()
        return AppEnvironment(transport: URLSessionTransport(), secrets: KeychainSecrets(), defaults: .standard,
                              deviceLabel: UIDevice.current.model, speak: { speaker.say($0) })
    }
}
