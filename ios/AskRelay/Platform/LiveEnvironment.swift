//  LiveEnvironment.swift — the device side of Core's seam: URLSession, the Keychain, the speaker.
//  Core/Network/Transport.swift declares the protocols; the tests use fakes in their place.

import Foundation
import UIKit

/// Where the app keeps its relay tokens on a device: the Keychain, behind Core's protocol.
struct KeychainSecrets: SecretStore {
    /// Reads a token.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `String?`, nil when none is kept.
    func get(_ key: String) -> String? { Keychain.get(key) }

    /// Keeps a token, in place of the one before.
    ///
    /// - Parameters:
    ///   - value: `String`.
    ///   - key: `String`.
    func set(_ value: String, for key: String) { Keychain.set(value, for: key) }

    /// Forgets a token.
    ///
    /// - Parameter key: `String`.
    func delete(_ key: String) { Keychain.delete(key) }
}

/// HTTP over URLSession, for every request the app model makes.
struct URLSessionTransport: HTTPTransport {
    /// One shared session: connections to the relay stay open between asks. `waitsForConnectivity` stays false: an ask
    /// must fail fast. The first-contact rule of the app model (`attemptContact`: one more try after a pause, another
    /// when the scene is active again) is what covers iOS's local-network alert.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Sends a request and waits for the whole reply.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `(Data, HTTPURLResponse)`, whatever its status.
    /// - Throws: `URLError` when the relay is not reached, `RelayError.badResponse` when the reply is not HTTP.
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await Self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        return (data, http)
    }

    /// Sends a request and hands the reply over line by line, as it comes: the stream of an ask.
    ///
    /// `URLSession.AsyncBytes.lines` drops empty lines: `SSEParser` does without them. Ending the stream ends the
    /// request.
    ///
    /// - Parameter request: `URLRequest`.
    /// - Returns: `(HTTPURLResponse, AsyncThrowingStream<String, Error>)`, the head at once, then the lines. The stream
    ///   throws when the connection breaks.
    /// - Throws: `URLError` when the relay is not reached, `RelayError.badResponse` when the reply is not HTTP.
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
    /// Gathers what the app model needs of the device it runs on. The app makes one, at its start.
    ///
    /// - Returns: `AppEnvironment`.
    @MainActor static func live() -> AppEnvironment {
        let speaker = Speaker()
        return AppEnvironment(
            transport: URLSessionTransport(), secrets: KeychainSecrets(), defaults: .standard,
            deviceLabel: UIDevice.current.model, speak: { speaker.say($0) })
    }
}
