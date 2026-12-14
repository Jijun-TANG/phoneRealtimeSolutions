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
    case noCamera  // the simulator, or a camera that cannot be opened: the demo question stands in
    case denied  // camera access is off in Settings

    /// Whether a tap on the shutter gives a photo. Without a camera it is one of the demo question.
    var shutterWorks: Bool {
        self == .ready || self == .noCamera
    }
}

/// The back camera: a running session whose newest frame is kept, ready to become a photo.
///
/// Safe to share between threads: the session is set up, started and stopped on `queue` only, and what threads share is
/// behind `lock`.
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

    /// Asks for permission if needed, configures once, starts.
    ///
    /// A `stop()` that arrives while this still waits (for the permission alert, for the queue) wins: the session is
    /// not started and the answer is `.starting`.
    ///
    /// - Returns: `CameraState`, `.ready` when frames are on their way, `.denied` without the permission, `.noCamera`
    ///   when there is none or it cannot be opened.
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

    /// Stops the session, switches the light off and forgets the last frame.
    ///
    /// Returns at once: the work is done on the camera's queue. A `start()` still on its way gives up.
    func stop() {
        setWanted(false)
        queue.async {
            _ = self.setTorch(false)
            if self.session.isRunning { self.session.stopRunning() }
            self.clearLatest()
        }
    }

    /// Switches the back camera's light.
    ///
    /// - Parameter on: `Bool`.
    /// - Returns: `Bool`, whether it is on now: false too when there is no light or iOS refuses it.
    func setTorch(_ on: Bool) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            device.hasTorch, device.isTorchAvailable, (try? device.lockForConfiguration()) != nil
        else { return false }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
        return on
    }

    /// Sets how the next photo is turned to stand upright on the screen as it is held now.
    ///
    /// - Parameter turn: `CGImagePropertyOrientation`, the `frame` half of `cameraTurn`.
    func setUpright(_ turn: CGImagePropertyOrientation) {
        lock.lock()
        upright = turn
        lock.unlock()
    }

    /// Notes whether the camera should run: the last call of `start()` or `stop()` decides.
    ///
    /// - Parameter value: `Bool`.
    private func setWanted(_ value: Bool) {
        lock.lock()
        wanted = value
        lock.unlock()
    }

    /// Reads the note of `setWanted(_:)`, on any thread.
    ///
    /// - Returns: `Bool`, false when a `stop()` came last.
    private func isWanted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wanted
    }

    /// Forgets the newest frame, so that no photo is made of a scene long gone.
    private func clearLatest() {
        lock.lock()
        latest = nil
        lock.unlock()
    }

    /// Sets the session up: the back camera in, frames out, focus on what is near. Runs on `queue`, until it succeeds
    /// once.
    ///
    /// - Returns: `Bool`, false when the camera cannot be opened.
    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
        else { return false }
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

    /// Keeps the newest frame. AVFoundation calls it on `queue`, for each frame of the running session.
    ///
    /// - Parameters:
    ///   - output: `AVCaptureOutput`, not used.
    ///   - sampleBuffer: `CMSampleBuffer`, the frame as the sensor delivers it, not turned.
    ///   - connection: `AVCaptureConnection`, not used.
    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        latest = buffer
        lock.unlock()
    }

    /// Makes the photo: the newest frame, upright and cut to what the preview shows. Safe to call from any thread.
    ///
    /// - Parameters:
    ///   - maxLongEdge: `CGFloat`, the most pixels on the long edge. A smaller picture is not enlarged.
    ///   - quality: `CGFloat`, of the JPEG, 0 to 1.
    ///   - visibleAspect: `CGFloat?`, width / height of the preview, nil for the whole frame.
    /// - Returns: `Data?`, a JPEG, nil when no frame has come yet or it could not be encoded.
    func snapshotJPEG(maxLongEdge: CGFloat, quality: CGFloat, visibleAspect: CGFloat?) -> Data? {
        lock.lock()
        let buffer = latest
        let upright = upright
        lock.unlock()
        guard let buffer else { return nil }
        return Self.jpeg(
            from: CIImage(cvPixelBuffer: buffer), upright: upright, maxLongEdge: maxLongEdge, quality: quality,
            visibleAspect: visibleAspect, context: context)
    }

    /// Turns a frame upright, crops it to the shape of the preview, scales it down and encodes it.
    ///
    /// It reads nothing of the camera, so that the tests can give it a frame they drew.
    ///
    /// - Parameters:
    ///   - frame: `CIImage`, as the sensor delivers it.
    ///   - upright: `CGImagePropertyOrientation`, the turn that makes it stand upright.
    ///   - maxLongEdge: `CGFloat`, the most pixels on the long edge.
    ///   - quality: `CGFloat`, of the JPEG, 0 to 1.
    ///   - visibleAspect: `CGFloat?`, width / height of the preview, nil for the whole frame.
    ///   - context: `CIContext`, the renderer: slow to make, so the caller keeps one.
    /// - Returns: `Data?`, nil when it could not be encoded.
    static func jpeg(
        from frame: CIImage, upright: CGImagePropertyOrientation, maxLongEdge: CGFloat, quality: CGFloat,
        visibleAspect: CGFloat?, context: CIContext
    ) -> Data? {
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
            image = image.applyingFilter(
                "CILanczosScaleTransform",
                parameters: [kCIInputScaleKey: maxLongEdge / longEdge, kCIInputAspectRatioKey: 1.0])
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        return context.jpegRepresentation(of: image, colorSpace: colorSpace, options: options)
    }
}

/// Makes the JPEG of a picture that did not come from the camera: a photo from the library, the demo question.
///
/// The result is like that of a camera frame: scaled, re-encoded, no EXIF.
///
/// - Parameters:
///   - image: `UIImage`.
///   - maxLongEdge: `CGFloat`, the most pixels on the long edge. A smaller picture is not enlarged.
///   - quality: `CGFloat`, of the JPEG, 0 to 1.
/// - Returns: `Data?`, nil for an empty picture.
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

/// The live picture of the camera, as a SwiftUI view.
struct CameraPreview: UIViewRepresentable {
    let camera: CameraController

    /// Makes the live picture. It fills the view: what does not fit is cut, here and in the photo.
    ///
    /// - Parameter context: `Context`, not used.
    /// - Returns: `PreviewView`.
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.camera = camera
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    /// Nothing to do: the picture follows the session and the screen by itself.
    ///
    /// - Parameters:
    ///   - view: `PreviewView`.
    ///   - context: `Context`.
    func updateUIView(_ view: PreviewView, context: Context) {}

    /// The live picture, upright however the phone is held. It tells the camera, so that the photo
    /// is what the preview shows.
    final class PreviewView: UIView {
        var camera: CameraController?
        private var turns: NSKeyValueObservation?

        /// The preview is the view's own layer: it is resized with the view.
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        /// That layer under its real type.
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// Watches the scene, not the layout: a flip from one landscape to the other changes no size,
        /// so no layout pass follows it and the picture would stay upside down.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            turns = window?.windowScene?.observe(\.effectiveGeometry, options: .initial) { [weak self] scene, _ in
                MainActor.assumeIsolated { self?.turn(to: scene.effectiveGeometry.interfaceOrientation) }
            }
        }

        /// Turns the live picture, and the photos from now on, the way the screen is held.
        ///
        /// - Parameter orientation: `UIInterfaceOrientation`.
        private func turn(to orientation: UIInterfaceOrientation) {
            let turn = orientation.cameraTurn
            if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(turn.angle) {
                connection.videoRotationAngle = turn.angle
            }
            camera?.setUpright(turn.frame)
        }
    }
}
