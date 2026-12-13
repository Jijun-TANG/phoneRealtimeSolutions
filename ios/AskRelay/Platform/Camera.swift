//  Camera.swift — one tap = capture. The newest video frame is always in memory, so "taking
//  the photo" is just scaling and JPEG-encoding it (tens of milliseconds, no shutter delay).

import AVFoundation
import CoreImage
import SwiftUI
import UIKit

/// What answer mode shows in place of the live picture, and whether the shutter works.
enum CameraState: Equatable, Sendable {
    case starting  // not asked yet, or on its way
    case ready
    case noCamera  // the simulator: the demo question stands in
    case denied  // camera access is off in Settings
}

final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "askrelay.camera")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?  // guarded by `lock`
    private var upright = CGImagePropertyOrientation.right  // guarded by `lock`: the turn of `setUpright(_:)`
    private var wanted = false  // guarded by `lock`: the last of start() / stop() that was called
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// True when this device has a back camera (false in the simulator).
    static var hasCamera: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
    }

    /// False on a device whose back camera has no light (some iPads): the light button is then grey.
    static var hasTorch: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)?.hasTorch ?? false
    }

    /// Asks for permission if needed, configures once, starts. `.ready` when frames are on their way.
    /// A `stop()` that arrives while this still waits (for the permission alert, for the queue) wins:
    /// the session is not started and the answer is `.starting`.
    func start() async -> CameraState {
        guard Self.hasCamera else { return .noCamera }
        setWanted(true)
        guard await AVCaptureDevice.requestAccess(for: .video) else { return .denied }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard self.isWanted() else {
                    continuation.resume(returning: .starting)
                    return
                }
                if self.session.inputs.isEmpty, !self.configure() {
                    continuation.resume(returning: .noCamera)
                    return
                }
                if !self.session.isRunning {
                    self.clearLatest()  // never hand out a frame from before the pause
                    self.session.startRunning()
                }
                continuation.resume(returning: .ready)
            }
        }
    }

    func stop() {
        setWanted(false)
        queue.async {
            _ = self.setTorch(false)
            if self.session.isRunning { self.session.stopRunning() }
            self.clearLatest()
        }
    }

    /// Switches the back camera's light. Returns whether it is on now.
    func setTorch(_ on: Bool) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              device.hasTorch, device.isTorchAvailable, (try? device.lockForConfiguration()) != nil else { return false }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
        return on
    }

    /// How a frame is turned to stand upright on the screen as it is held now (see `cameraTurn`).
    func setUpright(_ turn: CGImagePropertyOrientation) {
        lock.lock()
        upright = turn
        lock.unlock()
    }

    private func setWanted(_ value: Bool) {
        lock.lock()
        wanted = value
        lock.unlock()
    }

    private func isWanted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wanted
    }

    private func clearLatest() {
        lock.lock()
        latest = nil
        lock.unlock()
    }

    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
        session.beginConfiguration()
        // 4K frames scaled down keep small print legible. 1080p is the fallback.
        session.sessionPreset = session.canSetSessionPreset(.hd4K3840x2160) ? .hd4K3840x2160 : .hd1920x1080
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        // Frames stay as the sensor delivers them. Turning each one costs work on every frame, and a new
        // angle on a running session rebuilds its pipeline: `snapshotJPEG` turns the one frame it takes.
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(0) {
            connection.videoRotationAngle = 0
        }
        session.commitConfiguration()
        if (try? device.lockForConfiguration()) != nil {
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isAutoFocusRangeRestrictionSupported { device.autoFocusRangeRestriction = .near }
            device.unlockForConfiguration()
        }
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        latest = buffer
        lock.unlock()
    }

    /// The newest frame, upright, cropped to what the preview shows (`visibleAspect` = width / height),
    /// scaled so its long edge is at most `maxLongEdge`, as JPEG. Safe to call from any thread.
    func snapshotJPEG(maxLongEdge: CGFloat, quality: CGFloat, visibleAspect: CGFloat?) -> Data? {
        lock.lock()
        let buffer = latest
        let upright = upright
        lock.unlock()
        guard let buffer else { return nil }
        return Self.jpeg(from: CIImage(cvPixelBuffer: buffer), upright: upright, maxLongEdge: maxLongEdge, quality: quality,
                         visibleAspect: visibleAspect, context: context)
    }

    static func jpeg(from frame: CIImage, upright: CGImagePropertyOrientation, maxLongEdge: CGFloat, quality: CGFloat,
                     visibleAspect: CGFloat?, context: CIContext) -> Data? {
        var image = frame.oriented(upright)
        if let aspect = visibleAspect, aspect > 0 {  // the preview is aspect-fill: its visible part is a centred crop
            let extent = image.extent
            var crop = extent
            if extent.width / extent.height > aspect {
                crop.size.width = extent.height * aspect
                crop.origin.x = extent.midX - crop.width / 2
            } else {
                crop.size.height = extent.width / aspect
                crop.origin.y = extent.midY - crop.height / 2
            }
            image = image.cropped(to: crop.integral)
        }
        let longEdge = max(image.extent.width, image.extent.height)
        if longEdge > maxLongEdge {
            image = image.applyingFilter("CILanczosScaleTransform",
                                         parameters: [kCIInputScaleKey: maxLongEdge / longEdge, kCIInputAspectRatioKey: 1.0])
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        return context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options)
    }
}

/// Photos and rendered images take the same path as camera frames: scaled, re-encoded, no EXIF.
func jpegForUpload(_ image: UIImage, maxLongEdge: CGFloat, quality: CGFloat = 0.7) -> Data? {
    let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    guard pixels.width > 0, pixels.height > 0 else { return nil }
    let factor = min(1, maxLongEdge / max(pixels.width, pixels.height))
    let size = CGSize(width: (pixels.width * factor).rounded(), height: (pixels.height * factor).rounded())
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    format.opaque = true
    let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: size))  // also applies the orientation
    }
    return resized.jpegData(compressionQuality: quality)
}

extension UIInterfaceOrientation {
    /// What makes a picture of the back camera stand upright on a screen held this way: the angle for the
    /// preview, and the same turn for a frame. The sensor sees upright with the charging port on the right.
    /// ponytail: a fixed table, for a sensor mounted as on the iPhones and iPads of today. One mounted
    /// otherwise (a foldable) needs `AVCaptureDevice.RotationCoordinator`, and that device to test it on.
    var cameraTurn: (angle: CGFloat, frame: CGImagePropertyOrientation) {
        switch self {
        case .landscapeRight: (0, .up)
        case .landscapeLeft: (180, .down)
        case .portraitUpsideDown: (270, .left)
        default: (90, .right)  // portrait
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraController

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.camera = camera
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    /// The live picture, upright however the phone is held. It tells the camera, so that the photo
    /// is what the preview shows.
    final class PreviewView: UIView {
        var camera: CameraController?
        private var turns: NSKeyValueObservation?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// Watches the scene, not the layout: a flip from one landscape to the other changes no size,
        /// so no layout pass follows it and the picture would stay upside down.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            turns = window?.windowScene?.observe(\.effectiveGeometry, options: .initial) { [weak self] scene, _ in
                MainActor.assumeIsolated { self?.turn(to: scene.effectiveGeometry.interfaceOrientation) }
            }
        }

        private func turn(to orientation: UIInterfaceOrientation) {
            let turn = orientation.cameraTurn
            if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(turn.angle) {
                connection.videoRotationAngle = turn.angle
            }
            camera?.setUpright(turn.frame)
        }
    }
}
