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
    ///
    /// `AnswerView` passes it on to `AnswerControls`, which greys the shutter button while it is false, and
    /// `PhotoTaker.shoot` asks once more before it takes a photo. The state itself is what `CameraController.start`
    /// answered. When the screen is left, `AnswerView.deactivate` turns `ready` back into `starting`, so the button
    /// stays grey until the camera runs again.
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
    ///
    /// `start` reads this before anything else, so without a back camera the alert for the permission never appears. In
    /// the simulator `CameraArea` then shows `DemoQuestionView`, and a tap on the shutter photographs that question
    /// instead.
    static var hasCamera: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
    }

    /// False on a device whose back camera has no light (some iPads): the light button is then grey.
    ///
    /// `AnswerView.activate` reads this once `start` has answered `ready`, and `AnswerControls` gets the result for the
    /// light button. A tap on that button goes to `setTorch`, which asks the device again, because a light that exists
    /// can still be unavailable for a while.
    static var hasTorch: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)?.hasTorch ?? false
    }

    /// Asks for permission if needed, configures once, starts.
    ///
    /// A `stop()` that arrives while this still waits (for the permission alert, for the queue) wins: the session is
    /// not started and the answer is `.starting`.
    ///
    /// `AnswerView.activate` calls this each time the Answer tab comes on screen, also when the app returns from the
    /// background. The main actor, which draws the screen, stays free meanwhile: the wait for the permission is
    /// asynchronous, and the slow calls to AVFoundation run on `queue`, the camera's own line of work, one after the
    /// other. `AnswerView.deactivate` may call `stop` at any moment in between, which is why `isWanted` is asked on
    /// that queue, just before the camera starts. From then on `captureOutput` keeps the newest frame, and
    /// `AnswerView.activate` goes on to `AppModel.prepare`, which gets the relay ready.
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
    ///
    /// When another tab is chosen, when the app goes to the background and when the screen disappears,
    /// `AnswerView.deactivate` comes here. The work waits its turn on `queue`, behind a `start` that may still run
    /// there, so the two never touch the session at the same time. Afterwards `captureOutput` is not called any more
    /// and `snapshotJPEG` has nothing to give. A question that is already on its way to the relay is not affected.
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
    /// Two ways lead here. `AnswerView.switchTorch` calls it on the main actor when the light button is tapped, and
    /// shows what comes back, so the button never claims a light that is off. `stop` calls it on the camera's queue, so
    /// that the light does not stay on when the screen is left. Both need AVFoundation's lock on the device first, and
    /// without it nothing changes.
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
    /// The value comes from `PreviewView.turn`, on the main actor, once when the preview appears and again after each
    /// turn of the screen. It then waits here until the next tap on the shutter, when `snapshotJPEG` reads it on a
    /// background thread, together with the newest frame. The lock keeps the two threads apart.
    ///
    /// - Parameter turn: `CGImagePropertyOrientation`, the `frame` half of `cameraTurn`.
    func setUpright(_ turn: CGImagePropertyOrientation) {
        lock.lock()
        upright = turn
        lock.unlock()
    }

    /// Notes whether the camera should run: the last call of `start()` or `stop()` decides.
    ///
    /// `start` and `stop` call this before they put any work on `queue`. The note is therefore right at once, while the
    /// work itself may still have to wait behind other work. When its turn has come, `isWanted` reads the note there.
    ///
    /// - Parameter value: `Bool`.
    private func setWanted(_ value: Bool) {
        lock.lock()
        wanted = value
        lock.unlock()
    }

    /// Reads the note of `setWanted(_:)`, on any thread.
    ///
    /// Only `start` asks, in the block it has put on `queue`, as the last check before the camera is set up and
    /// started. The alert for the permission can have been on screen for a long time by then, and the user may have
    /// left the Answer tab meanwhile. The camera then stays off and `start` answers `starting`.
    ///
    /// - Returns: `Bool`, false when a `stop()` came last.
    private func isWanted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wanted
    }

    /// Forgets the newest frame, so that no photo is made of a scene long gone.
    ///
    /// Both callers run it on `queue`: `start` just before the session runs again, `stop` right after it has stopped. A
    /// tap that comes before the first new frame then finds nothing, and the banner says that the camera has no picture
    /// yet.
    private func clearLatest() {
        lock.lock()
        latest = nil
        lock.unlock()
    }

    /// Sets the session up: the back camera in, frames out, focus on what is near. Runs on `queue`, until it succeeds
    /// once.
    ///
    /// This happens the first time `start` runs, when the session has no camera attached yet. The session keeps its
    /// set-up through every `stop`, so later starts skip it. The controller also registers here for the frames, and
    /// `captureOutput` then gets them on the same queue as this work. When it fails, `start` answers `noCamera` and the
    /// demo question stands in.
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
    /// `configure` has registered the controller for these calls. They begin when `start` has started the session and
    /// end with `stop`. Each one only keeps a reference under the lock and leaves the heavy work for the moment of a
    /// tap, so `queue` is soon free for the next frame. `snapshotJPEG` picks the frame up from another thread. There is
    /// no camera in `CameraTests`, which calls it by hand with frames it has drawn.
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
    /// A tap on the shutter leads here through `PhotoTaker.shoot`, once `AppModel.shutter` has allowed the photo. It
    /// runs in a detached task, which means away from the main actor, while new frames keep coming in on `queue`. The
    /// lock is held only to copy the frame and its turn, and `jpeg` does the slow part afterwards. The photo then goes
    /// back to the main actor and on to `AppModel.photoTaken`, which shows it for review or sends it at once.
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
    /// `snapshotJPEG` hands it the frame and the turn it has just copied, on the background thread of that tap. The
    /// turn comes first, because the crop is measured on the upright picture. The scaling comes last, because the long
    /// edge that counts is the one that is left after the crop. The bytes that come out are the photo from then on: the
    /// review shows them, `RelayClient.ask` sends them, and the relay passes them to the model as they are.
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
/// `PhotoTaker.use` calls this for a photo picked in the library, after it was loaded, and `DemoQuestionView.photo` for
/// the drawn question of the simulator. Both run on the main actor, unlike the photo of the camera, which is made on a
/// background thread. What comes out then goes the same way as a camera photo, to `AppModel.photoTaken`. Without a
/// result the banner says that the photo could not be read.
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
    ///
    /// `PreviewView.turn` reads it at each turn of the screen and splits it: the angle goes to the live picture, the
    /// turn of the frame to `CameraController.setUpright` for the photos. Both halves come from one row of the table,
    /// so a photo always stands like the preview. `CameraTests` checks every row with a drawn frame.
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
    /// SwiftUI calls this when `CameraArea` switches to the live picture: the camera is `ready`, and no photo is under
    /// review. It only connects the view to the session that `CameraController.start` has started, and neither starts
    /// nor stops anything itself. Once the view is in a window, `didMoveToWindow` follows and turns the picture
    /// upright.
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
    /// SwiftUI requires this method and calls it after `makeUIView`, and later when the view gets new values. The only
    /// value is the camera, and `AnswerView` keeps the same one as long as it lives. A turn of the screen arrives by
    /// another way, through `PreviewView.didMoveToWindow`.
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
        ///
        /// `CameraPreview.makeUIView` reads it to connect the layer to the camera's session, and `turn` to set the
        /// angle of the live picture. The cast cannot fail, because `layerClass` has UIKit build the view on exactly
        /// this kind of layer.
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// Watches the scene, not the layout: a flip from one landscape to the other changes no size,
        /// so no layout pass follows it and the picture would stay upside down.
        ///
        /// UIKit calls this on the main thread when the view made by `CameraPreview.makeUIView` enters a window, and
        /// once more when it leaves. The observation it starts reports how the screen is held now, then every change,
        /// and each report ends in `turn`. When the view leaves there is no scene any more, and the observation ends
        /// with it.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            turns = window?.windowScene?.observe(\.effectiveGeometry, options: .initial) { [weak self] scene, _ in
                MainActor.assumeIsolated { self?.turn(to: scene.effectiveGeometry.interfaceOrientation) }
            }
        }

        /// Turns the live picture, and the photos from now on, the way the screen is held.
        ///
        /// Each report of the observation in `didMoveToWindow` ends here, on the main actor: one at the start, then one
        /// after each turn of the screen. The live picture turns at once, through the connection of the layer, and
        /// `CameraController.setUpright` remembers the turn for the next photo. The second happens even while the layer
        /// has no connection to a camera yet.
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
