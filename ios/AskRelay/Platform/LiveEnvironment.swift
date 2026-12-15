//  LiveEnvironment.swift — the device side of Core's seam: URLSession, direct mode's engine, the Keychain, the speaker.
//  Core/Network/Transport.swift declares the protocols; the tests use fakes in their place.

import Foundation
import UIKit

/// Where the app keeps its relay tokens on a device: the Keychain, behind Core's protocol.
struct KeychainSecrets: SecretStore {
    /// Reads a token.
    ///
    /// `AppModel.init` calls this once for every saved relay, before the first screen is drawn, with the name that
    /// `StoredState.tokenKey` makes. The tokens then live in `AppModel.tokens`, where every request finds them, and the
    /// Keychain is not asked again. In the tests `MemorySecrets` stands in its place.
    ///
    /// - Parameter key: `String`.
    /// - Returns: `String?`, nil when none is kept.
    func get(_ key: String) -> String? { Keychain.get(key) }

    /// Keeps a token, in place of the one before.
    ///
    /// Only `AppModel.setToken` writes a token: after a sign-in, after a pairing link, and when a changed password has
    /// brought a new one. In the same step it puts the token into `AppModel.tokens`, so the next request already
    /// carries it.
    ///
    /// - Parameters:
    ///   - value: `String`.
    ///   - key: `String`.
    func set(_ value: String, for key: String) { Keychain.set(value, for: key) }

    /// Forgets a token.
    ///
    /// When a relay is removed or its sign-in ends, `AppModel.remove` and `AppModel.endSignIn` give `AppModel.setToken`
    /// no token, and it comes here. The copy in `AppModel.tokens` goes at the same time. `AppModel.route` then decides
    /// which screen comes next.
    ///
    /// - Parameter key: `String`.
    func delete(_ key: String) { Keychain.delete(key) }
}

/// HTTP over URLSession, for every request the app model makes to a relay. `DirectTransport` stands in front of it.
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
    /// `RelayClient.send` uses this for every request except the ask, and `AppModel.signInWithGoogle` for one request
    /// to Google. Waiting for the reply does not hold up the screen, and when the waiting task is cancelled the request
    /// is given up with it. The status is not judged here: `RelayClient.send` turns a refusal into a `RelayError`. The
    /// tests of the app model put `FakeTransport` in its place.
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
    /// `RelayClient.ask` calls this once for each attempt at an ask, and gets an answer as soon as the head of the
    /// reply is there, long before the model has finished. From then on the task made here reads line after line, while
    /// `RelayClient.ask` puts the lines together into events, which end in `AskItem.apply`. When the reader goes away,
    /// that task is cancelled and the connection with it. This does not stop the relay: it runs the ask to its end and
    /// can replay it.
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
    /// Gathers what the app model needs of the device it runs on. The app makes one, at its start (`AskRelayApp`).
    ///
    /// The transport has two ends: `DirectTransport` answers direct mode inside the app and hands everything else to
    /// `URLSessionTransport`.
    ///
    /// `AskRelayApp` hands the result to `AppModel.init` before the first screen is drawn. From then on every
    /// `RelayClient` gets its transport out of it, `AppModel.setToken` the Keychain, and `AppModel.apply` the voice.
    /// The closure for speaking is the only one to hold the `Speaker`, which therefore lives as long as the model. The
    /// tests build an environment of their own, with `FakeTransport` and `MemorySecrets`.
    ///
    /// - Returns: `AppEnvironment`.
    @MainActor static func live() -> AppEnvironment {
        let speaker = Speaker()
        return AppEnvironment(
            transport: DirectTransport(network: URLSessionTransport()), secrets: KeychainSecrets(), defaults: .standard,
            deviceLabel: UIDevice.current.model, speak: { speaker.say($0) })
    }
}
