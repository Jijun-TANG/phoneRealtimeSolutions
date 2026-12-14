//  RelayHost.swift — what runs behind Relay mode's screen: the HTTP server with the relay in it, the
//  settings it keeps, and what a phone needs to pair: this device's address and a QR code.

import CoreImage.CIFilterBuiltins
import Network
import Observation
import UIKit

/// Relay mode's state: the server, the settings of the model, the link a phone scans, the last asks.
@MainActor
@Observable
final class RelayHost {
    static let port: UInt16 = 8010

    var state = "Starting…"
    var address: String?
    var log: [String] = []
    var settings: LLMSettings
    var apiKey: String

    @ObservationIgnored let token: String
    @ObservationIgnored private var server: HTTPServer?
    @ObservationIgnored private var core: RelayCore?
    @ObservationIgnored private let name = UIDevice.current.name
    @ObservationIgnored private let kind = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

    /// Reads the settings, the API key and the token kept on this device. The first use makes the token.
    init() {
        settings =
            UserDefaults.standard.data(forKey: "relay.settings")
            .flatMap { try? JSONDecoder().decode(LLMSettings.self, from: $0) } ?? LLMSettings()
        apiKey = Keychain.get("relay-mode.api-key") ?? ""
        if let stored = Keychain.get("relay-mode.token") {
            token = stored
        } else {  // one random token per device, created on first use
            var generator = SystemRandomNumberGenerator()
            token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
            Keychain.set(token, for: "relay-mode.token")
        }
    }

    /// Where the phones find this relay, nil without a Wi-Fi address.
    var publicURL: String? {
        address.map { "http://\($0):\(Self.port)" }
    }

    /// What a phone scans: askrelay://pair?url=…&token=…&name=…&kind=ipad. nil without a Wi-Fi address.
    var pairingLink: String? {
        guard let publicURL else { return nil }
        var components = URLComponents()
        components.scheme = "askrelay"
        components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "url", value: publicURL), URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "name", value: name), URLQueryItem(name: "kind", value: kind),
        ]
        return components.string
    }

    /// Starts the server, looks up this device's address and keeps the screen on.
    ///
    /// A second call does nothing before `stop()`, even when the listener has failed since.
    func start() {
        guard server == nil else { return }
        let core = RelayCore(token: token, name: name, kind: kind, settings: settings, apiKey: apiKey) {
            [weak self] line in
            Task { @MainActor in self?.append(line) }
        }
        do {
            let server = try HTTPServer(port: Self.port, serviceName: name) { request, responder in
                await core.handle(request, responder)
            }
            server.start { [weak self] listenerState in
                let text: String
                switch listenerState {
                case .ready: text = "Listening"
                case .failed(let error): text = "Stopped: \(error.localizedDescription)"
                case .waiting(let error): text = "Waiting: \(error.localizedDescription)"
                case .cancelled: text = "Stopped"
                default: text = "Starting…"
                }
                Task { @MainActor in self?.state = text }
            }
            self.server = server
            self.core = core
        } catch {
            state = "Could not start: \(error.localizedDescription)"
        }
        address = LocalNetwork.wifiAddress()
        UIApplication.shared.isIdleTimerDisabled = true  // a relay that sleeps answers nobody
        #if targetEnvironment(simulator)
            // The simulator shares the Mac's network: tests pair through localhost with this link.
            let link =
                pairingLink?.replacingOccurrences(of: publicURL ?? "", with: "http://localhost:\(Self.port)")
                ?? "askrelay://pair?url=http://localhost:\(Self.port)&token=\(token)&name=Simulator&kind=\(kind)"
            try? link.write(
                to: URL.documentsDirectory.appending(path: "pairing-link.txt"), atomically: true, encoding: .utf8)
        #endif
    }

    /// Stops the server and lets the screen sleep again.
    func stop() {
        server?.stop()
        server = nil
        core = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Keeps the settings and the key on this device and gives them to the running relay, for its next ask.
    func applySettings() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "relay.settings")
        Keychain.set(apiKey, for: "relay-mode.api-key")
        if let core {
            let settings = settings
            let apiKey = apiKey
            Task { await core.update(settings: settings, apiKey: apiKey) }
        }
    }

    /// Puts a line on top of the log, with the time. The log keeps a hundred.
    ///
    /// - Parameter line: `String`.
    private func append(_ line: String) {
        log.insert(Date.now.formatted(date: .omitted, time: .standard) + "  " + line, at: 0)
        if log.count > 100 { log.removeLast() }
    }
}

/// Where other devices reach this one.
enum LocalNetwork {
    /// Looks up this device's IPv4 address on Wi-Fi (en0).
    ///
    /// - Returns: `String?`, nil when Wi-Fi is off or not joined.
    static func wifiAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let socketAddress = interface.ifa_addr, socketAddress.pointee.sa_family == UInt8(AF_INET),
                String(cString: interface.ifa_name) == "en0"
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    socketAddress, socklen_t(socketAddress.pointee.sa_len), &host, socklen_t(host.count),
                    nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
}

/// A text as a QR code.
enum QRCode {
    /// Draws a text as a QR code, ten pixels to a square.
    ///
    /// - Parameter text: `String`.
    /// - Returns: `UIImage?`, nil when the text is too long for a code.
    static func image(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
            let rendered = CIContext().createCGImage(output, from: output.extent)
        else { return nil }
        return UIImage(cgImage: rendered)
    }
}
