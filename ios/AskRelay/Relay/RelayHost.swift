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
    var model = ModelSettings.load()

    @ObservationIgnored let token: String
    @ObservationIgnored private var server: HTTPServer?
    @ObservationIgnored private var core: RelayCore?
    @ObservationIgnored private let name = UIDevice.current.name
    @ObservationIgnored private let kind = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"

    /// Reads the token kept on this device. The first use makes it.
    ///
    /// `RelayModeView` makes it when Relay mode comes on screen, on the main actor, where the screen is drawn. Its
    /// `model` is filled by `ModelSettings.load` as it is made: the provider, the model and the key, the same choice
    /// that direct mode uses. Nothing listens yet: `start` follows when the screen has appeared, and takes that choice
    /// and the token read here. The token stays the same from one run to the next, so a phone that was paired once can
    /// come back without another scan, as long as the address has not changed.
    init() {
        if let stored = Keychain.get("relay-mode.token") {
            token = stored
        } else {  // one random token per device, created on first use
            var generator = SystemRandomNumberGenerator()
            token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
            Keychain.set(token, for: "relay-mode.token")
        }
    }

    /// Where the phones find this relay, nil without a Wi-Fi address.
    ///
    /// `RelayModeView.statusSection` shows it, and `pairingLink` puts it into the QR code. It has a value once `start`
    /// has looked up the address. That happens only there, so after a change of Wi-Fi the relay has to be stopped and
    /// started again.
    var publicURL: String? {
        address.map { "http://\($0):\(Self.port)" }
    }

    /// What a phone scans: askrelay://pair?url=…&token=…&name=…&kind=ipad. nil without a Wi-Fi address.
    ///
    /// `RelayModeView.pairingSection` has `QRCode.image` draw it, and the Camera app of a phone reads it from the
    /// screen. The link opens AskRelay on that phone, where `AppModel.handle` has it read by `RelayLink` and asks the
    /// user before a new relay is stored. On the Mac `app.pair` prints a link of the same form. Whoever scans the code
    /// holds the token and can ask questions through this relay.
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
    ///
    /// `RelayModeView` calls this in a task as soon as it appears. First `RelayCore` reads its history, then the server
    /// opens the port, then the address is looked up for the QR code. The requests do not pass through here afterwards:
    /// the server hands them to `RelayCore.handle` by itself. Two kinds of news do come back, the state of the listener
    /// and a line for each ask that has ended. They come from other threads, so each hops to the main actor before the
    /// screen shows it.
    func start() {
        guard server == nil else { return }
        let core = RelayCore(token: token, name: name, kind: kind, settings: model.llm, apiKey: model.apiKey) {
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
    ///
    /// The button of `RelayModeView.stopSection` calls this, just before the device becomes a scanner again. No new
    /// phone gets in from then on, while an ask that still runs holds on to `RelayCore` and ends as usual. Going to the
    /// background does not lead here: iPadOS then suspends the app as it is, and the phones get no answer.
    func stop() {
        server?.stop()
        server = nil
        core = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Keeps the settings and the key on this device and gives them to the running relay, for its next ask.
    ///
    /// Called by `RelayModeView` at each change of `model`. `ModelSettings.save` stores them for the next start, then
    /// `RelayCore.update` gets them, in a task of its own: the relay may be serving an ask.
    ///
    /// Each change in the form of `RelayModeView` leads here, so also while somebody is typing. When Relay mode starts
    /// again, its new `RelayHost` reads the stored choice back with `ModelSettings.load`, and so does `DirectTransport`
    /// before each request of direct mode, which shares the choice. If the server could not be made there is no core,
    /// and only the stored choice changes.
    func applySettings() {
        model.save()
        guard let core else { return }
        Task { [model] in await core.update(settings: model.llm, apiKey: model.apiKey) }
    }

    /// Puts a line on top of the log, with the time. The log keeps a hundred.
    ///
    /// `RelayCore.ask` writes one line as the last step of each ask it has run. The closure it got from `start` hops
    /// from there to the main actor, because `RelayModeView.logSection` shows the lines on screen. They are kept in
    /// memory only and are gone when Relay mode ends.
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
    /// `RelayHost.start` asks this once, after the server was started, and keeps the result in `address`. It goes into
    /// the QR code, and each paired phone keeps it as the address of this relay. The Mac relay as a rule gives its name
    /// ending in `.local` instead, which stays good when the numeric address changes. An iPad that gets another address
    /// has to be paired again.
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
    /// `RelayModeView.pairingSection` calls this while the screen is being drawn, on the main actor, with the text of
    /// `RelayHost.pairingLink`. The picture is not kept: it is made anew each time the screen is drawn. It is meant for
    /// the Camera app of a phone, and AskRelay itself never reads a QR code.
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
