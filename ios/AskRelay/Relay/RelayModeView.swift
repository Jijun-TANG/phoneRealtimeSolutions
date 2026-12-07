//  RelayModeView.swift — this device as the relay: status, pairing QR, model settings, live log.

import CoreImage.CIFilterBuiltins
import Network
import Observation
import SwiftUI
import UIKit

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

    init() {
        settings = UserDefaults.standard.data(forKey: "relay.settings")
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

    var publicURL: String? {
        address.map { "http://\($0):\(Self.port)" }
    }

    /// askrelay://pair?url=…&token=…&name=…&kind=ipad — what a phone scans.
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

    func start() {
        guard server == nil else { return }
        let core = RelayCore(token: token, name: name, kind: kind, settings: settings, apiKey: apiKey) { [weak self] line in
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
        let link = pairingLink?.replacingOccurrences(of: publicURL ?? "", with: "http://localhost:\(Self.port)")
            ?? "askrelay://pair?url=http://localhost:\(Self.port)&token=\(token)&name=Simulator&kind=\(kind)"
        try? link.write(to: URL.documentsDirectory.appending(path: "pairing-link.txt"), atomically: true, encoding: .utf8)
        #endif
    }

    func stop() {
        server?.stop()
        server = nil
        core = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func applySettings() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: "relay.settings")
        Keychain.set(apiKey, for: "relay-mode.api-key")
        if let core {
            let settings = settings, apiKey = apiKey
            Task { await core.update(settings: settings, apiKey: apiKey) }
        }
    }

    private func append(_ line: String) {
        log.insert(Date.now.formatted(date: .omitted, time: .standard) + "  " + line, at: 0)
        if log.count > 100 { log.removeLast() }
    }
}

enum LocalNetwork {
    /// This device's IPv4 address on Wi-Fi (en0).
    static func wifiAddress() -> String? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let interface = pointer.pointee
            guard let socketAddress = interface.ifa_addr, socketAddress.pointee.sa_family == UInt8(AF_INET),
                  String(cString: interface.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socketAddress, socklen_t(socketAddress.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return nil
    }
}

enum QRCode {
    static func image(for text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let rendered = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: rendered)
    }
}

struct RelayModeView: View {
    @Bindable var model: AppModel
    @State private var host = RelayHost()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Relay", value: host.state)
                    LabeledContent("Address", value: host.publicURL ?? "no Wi-Fi address")
                } header: {
                    Text("Status")
                } footer: {
                    Text("Keep this app open and on screen: iPadOS pauses it in the background. History stays on this device. Search and the practice page need the Mac relay.")
                }

                Section("Pair a phone") {
                    if let link = host.pairingLink, let code = QRCode.image(for: link) {
                        Image(uiImage: code)
                            .interpolation(.none).resizable().scaledToFit()
                            .frame(maxWidth: 280).frame(maxWidth: .infinity)
                            .accessibilityLabel("Pairing QR code")
                        Text("Scan this with the iPhone Camera app, then open it in AskRelay.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        Text("Join a Wi-Fi network to show the pairing code.").foregroundStyle(.secondary)
                    }
                }

                Section {
                    Picker("Provider", selection: $host.settings.provider) {
                        Text("Claude (Anthropic)").tag("anthropic")
                        Text("OpenAI-compatible").tag("openai")
                        Text("Demo answers (no model)").tag("fake")
                    }
                    if host.settings.provider != "fake" {
                        SecureField("API key", text: $host.apiKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    if host.settings.provider == "openai" {
                        TextField("Base URL", text: $host.settings.baseURL)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        TextField("Model", text: $host.settings.model)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Toggle("Send the JSON schema", isOn: $host.settings.useSchema)
                    }
                    if host.settings.provider == "anthropic" {
                        TextField("One model for every deadline (optional)", text: $host.settings.model)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } header: {
                    Text("Model")
                } footer: {
                    Text(profileSummary)
                }

                Section("Recent asks") {
                    if host.log.isEmpty {
                        Text("Nothing yet.").foregroundStyle(.secondary)
                    }
                    ForEach(host.log.prefix(30), id: \.self) { line in
                        Text(line).font(.footnote.monospacedDigit())
                    }
                }

                Section {
                    Button("Stop the relay and scan instead", role: .destructive) {
                        host.stop()
                        model.role = .scanner
                    }
                }
            }
            .navigationTitle("Relay mode")
        }
        .task { host.start() }
        .onChange(of: host.settings) { host.applySettings() }
        .onChange(of: host.apiKey) { host.applySettings() }
    }

    private var profileSummary: String {
        RelayCore.deadlines.map { "\($0) s: \(DeadlineProfile.resolve(deadline: $0, settings: host.settings).text)" }
            .joined(separator: "   ")
    }
}
