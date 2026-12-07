//  ScreenStreamer.swift — Screen Copilot (iOS 27+)
//
//  Captures the whole iPhone screen with ScreenCaptureKit, sends JPEG frames to
//  the relay over a WebSocket and reports the relay's answers.
//
//  Bandwidth rules (matter on cellular):
//   • at most `fps` frames per second, with a trailing edge so the final,
//     settled screen of a scroll or animation is always sent;
//   • a frame that looks the same as the last one sent is not sent at all;
//   • one frame in flight at a time (newest frame wins, nothing queues up).
//
//  Info.plist → UIBackgroundModes: `screen-capture` (keep capturing while you use
//  other apps) and `audio` (speak answers while in the background).

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UIKit

nonisolated enum StreamerEvent: Sendable {
    case status(String)
    case answer(String, latencyMs: Int?)
    case skipped
    case framesSent(Int)
    case error(String)
    case stopped
}

nonisolated struct StreamerConfig: Sendable {
    var url: URL
    var token: String
    var fps: Double = 2           // upper bound; an unchanged screen sends nothing
    var maxSide: CGFloat = 1280   // long edge of frames sent to the relay
    var jpegQuality: CGFloat = 0.7
}

/// Not bound to the main actor: all mutable state lives on `queue`, a serial
/// queue that also receives the capture callbacks. UI-facing calls are marked
/// @MainActor and hop onto `queue`.
nonisolated final class ScreenStreamer: NSObject, @unchecked Sendable {
    private let onEvent: @Sendable (StreamerEvent) -> Void
    private let queue = DispatchQueue(label: "screen-copilot.streamer", qos: .userInitiated)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let urlSession = URLSession(configuration: .default)

    // State below is only touched on `queue`.
    private var config: StreamerConfig?
    private var screenPixels = CGSize(width: 1179, height: 2556)
    private var running = false
    private var stream: SCStream?
    private var socket: URLSessionWebSocketTask?
    private var reconnectPending = false
    private var latestBuffer: CVPixelBuffer?   // newest frame not yet considered
    private var flushScheduled = false
    private var sendInFlight = false
    private var lastSendTime: TimeInterval = 0
    private var lastFingerprint: [UInt8]?
    private var framesSent = 0
    private var keepAlive: DispatchSourceTimer?

    init(onEvent: @escaping @Sendable (StreamerEvent) -> Void) {
        self.onEvent = onEvent
        super.init()
    }

    // MARK: - Start / stop (main actor)

    @MainActor
    func start(_ config: StreamerConfig) {
        let pixels = Self.nativeScreenPixels()
        queue.sync {
            self.config = config
            self.screenPixels = pixels
            self.running = true
            self.framesSent = 0
            self.connect()
            self.startKeepAlive()
        }
        let picker = SCContentSharingPicker.shared
        var pickerConfig = SCContentSharingPickerConfiguration()
        pickerConfig.showsMicrophoneControl = false
        picker.defaultConfiguration = pickerConfig
        picker.add(self)
        picker.isActive = true
        picker.present()  // whole display; presentForCurrentApplication() limits capture to this app
        onEvent(.status("Choose “Entire Screen” to start"))
    }

    @MainActor
    func stop() {
        deactivatePicker()
        queue.async { self.teardown(reason: nil) }
    }

    @MainActor
    func deactivatePicker() {
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
    }

    @MainActor
    private static func nativeScreenPixels() -> CGSize {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.nativeBounds.size ?? CGSize(width: 1179, height: 2556)  // portrait pixels
    }

    // MARK: - Capture

    private func startCapture(with filter: SCContentFilter) {
        let (pixels, maxSide) = queue.sync { (screenPixels, config?.maxSide ?? 1280) }
        let configuration = SCStreamConfiguration()
        // Let ScreenCaptureKit deliver frames already scaled down (cheaper than doing it ourselves).
        let scale = min(1, maxSide / max(pixels.width, pixels.height))
        configuration.width = Int((pixels.width * scale).rounded())
        configuration.height = Int((pixels.height * scale).rounded())
        configuration.scalesToFit = true
        // Note: minimumFrameInterval / queueDepth are unavailable in the iOS 27 SDK; we throttle below.

        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            let message = error.localizedDescription
            queue.async { self.teardown(reason: "Capture setup failed: \(message)") }
            return
        }
        queue.sync { self.stream = newStream }
        newStream.startCapture { [weak self] error in
            guard let self else { return }
            if let error {
                let message = error.localizedDescription
                self.queue.async { self.teardown(reason: "Capture failed: \(message)") }
            } else {
                self.onEvent(.status("Streaming: switch to any app"))
            }
        }
    }

    /// Throttle with a trailing edge: at most one frame per 1/fps, and the last
    /// frame of a burst is always considered.
    private func scheduleFlush() {
        guard !flushScheduled, let fps = config?.fps else { return }
        flushScheduled = true
        let wait = max(0, lastSendTime + 1 / max(fps, 0.1) - ProcessInfo.processInfo.systemUptime)
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.flush() }
    }

    private func flush() {
        flushScheduled = false
        guard running, !sendInFlight, let buffer = latestBuffer, let cfg = config, let socket else { return }
        latestBuffer = nil
        autoreleasepool {
            let image = Self.scaled(CIImage(cvPixelBuffer: buffer), maxSide: cfg.maxSide)
            let thumb = fingerprint(of: image)
            if let last = lastFingerprint, !Self.hasChanged(last, thumb) { return }  // same screen
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            guard let jpeg = ciContext.jpegRepresentation(of: image, colorSpace: sRGB, options: [quality: cfg.jpegQuality]) else { return }
            lastFingerprint = thumb
            sendInFlight = true
            lastSendTime = ProcessInfo.processInfo.systemUptime
            socket.send(.data(jpeg)) { [weak self] error in
                let failure = error?.localizedDescription
                guard let self else { return }
                self.queue.async { self.didSend(failure: failure) }
            }
        }
    }

    private func didSend(failure: String?) {
        sendInFlight = false
        if let failure {
            onEvent(.error("Send failed: \(failure)"))
            reconnect()
            return
        }
        framesSent += 1
        onEvent(.framesSent(framesSent))
        if latestBuffer != nil { scheduleFlush() }  // a newer frame arrived meanwhile
    }

    private static func scaled(_ image: CIImage, maxSide: CGFloat) -> CIImage {
        let longSide = max(image.extent.width, image.extent.height)
        guard longSide > maxSide else { return image }
        return image.applyingFilter("CILanczosScaleTransform",
                                    parameters: [kCIInputScaleKey: maxSide / longSide, kCIInputAspectRatioKey: 1.0])
    }

    /// 32×64 grey thumbnail used to skip frames that look like the last one sent.
    private func fingerprint(of image: CIImage) -> [UInt8] {
        let width = 32, height = 64
        let scaleY = CGFloat(height) / image.extent.height
        let scaleX = CGFloat(width) / image.extent.width
        let small = image.applyingFilter("CILanczosScaleTransform",
                                         parameters: [kCIInputScaleKey: scaleY, kCIInputAspectRatioKey: scaleX / scaleY])
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { buffer in
            ciContext.render(small, toBitmap: buffer.baseAddress!, rowBytes: width,
                             bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .L8, colorSpace: nil)
        }
        return bytes
    }

    private static func hasChanged(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var changed = 0
        for i in 0..<min(a.count, b.count) where abs(Int(a[i]) - Int(b[i])) > 16 {
            changed += 1
        }
        return changed > 4  // more than ~0.2 % of the thumbnail moved
    }

    // MARK: - Relay connection

    private func connect() {
        guard running, let cfg = config else { return }
        reconnectPending = false
        var request = URLRequest(url: cfg.url)
        if !cfg.token.isEmpty {
            request.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
        }
        let task = urlSession.webSocketTask(with: request)
        socket = task
        lastFingerprint = nil  // resend the current screen after (re)connecting
        task.resume()
        receive(task)
        onEvent(.status("Connecting to relay…"))
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        let socketID = task.taskIdentifier
        task.receive { [weak self] result in
            guard let self else { return }
            let (text, failure): (String?, String?) = {
                switch result {
                case .success(.string(let string)): return (string, nil)
                case .success(.data(let data)): return (String(decoding: data, as: UTF8.self), nil)
                case .success: return (nil, nil)
                case .failure(let error): return (nil, error.localizedDescription)
                }
            }()
            let status = (task.response as? HTTPURLResponse)?.statusCode
            let rejected = failure != nil && (status == 401 || status == 403)
            self.queue.async {
                self.onMessage(socketID: socketID, text: text, failure: failure, rejected: rejected)
            }
        }
    }

    private func onMessage(socketID: Int, text: String?, failure: String?, rejected: Bool) {
        guard running, let socket, socket.taskIdentifier == socketID else { return }  // stale socket
        if rejected {
            teardown(reason: "Relay rejected the token")
            return
        }
        if let failure {
            onEvent(.error("Relay connection lost: \(failure)"))
            reconnect()
            return
        }
        if let text { handle(text) }
        receive(socket)
    }

    nonisolated private struct RelayEvent: Decodable {
        let type: String
        let text: String?
        let message: String?
        let latency_ms: Int?
    }

    private func handle(_ text: String) {
        guard let event = try? JSONDecoder().decode(RelayEvent.self, from: Data(text.utf8)) else { return }
        switch event.type {
        case "hello": onEvent(.status("Relay connected"))
        case "answer": onEvent(.answer(event.text ?? "", latencyMs: event.latency_ms))
        case "skip": onEvent(.skipped)
        case "error": onEvent(.error(event.message ?? "Relay error"))
        default: break  // "delta" = streamed tokens; not needed for speech
        }
    }

    private func reconnect() {
        guard running, !reconnectPending else { return }
        reconnectPending = true
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        sendInFlight = false
        onEvent(.status("Reconnecting in 2 s…"))
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.connect() }
    }

    /// Pings keep tunnels (Cloudflare, ngrok…) from closing an idle socket on a static screen.
    private func startKeepAlive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 20, repeating: 20)
        timer.setEventHandler { [weak self] in self?.socket?.sendPing { _ in } }
        timer.resume()
        keepAlive = timer
    }

    private func teardown(reason: String?) {
        guard running else { return }
        running = false
        stream?.stopCapture { _ in }
        stream = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        keepAlive?.cancel()
        keepAlive = nil
        latestBuffer = nil
        if let reason { onEvent(.error(reason)) }
        onEvent(.stopped)
    }
}

// MARK: - ScreenCaptureKit callbacks
// `nonisolated` keeps these off the main actor even when the project uses
// "Default Actor Isolation = MainActor" (the Xcode 26+ default for new apps).

nonisolated extension ScreenStreamer: SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        if let stream {
            stream.updateContentFilter(filter) { [weak self] error in
                if let error { self?.onEvent(.error("Couldn't update capture: \(error.localizedDescription)")) }
            }
        } else {
            startCapture(with: filter)
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        if stream == nil { queue.async { self.teardown(reason: nil) } }  // picker dismissed before starting
    }

    func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        let message = error.localizedDescription
        queue.async { self.teardown(reason: "Couldn't start sharing: \(message)") }
    }
}

nonisolated extension ScreenStreamer: SCStreamOutput {
    // Called on `queue`. Ticks without an image buffer mean "nothing changed".
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, running, let pixelBuffer = sampleBuffer.imageBuffer else { return }
        latestBuffer = pixelBuffer  // keep only the newest frame
        scheduleFlush()
    }
}

nonisolated extension ScreenStreamer: SCStreamDelegate {
    // Also fires when you stop sharing from the system controls.
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let message = error.localizedDescription
        queue.async { self.teardown(reason: "Capture stopped: \(message)") }
    }
}
