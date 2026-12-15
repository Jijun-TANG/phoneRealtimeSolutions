//  CameraTests.swift — a camera frame becomes an upright photo, cut like the preview, however the phone is held,
//  and the shutter hands the model that photo or the reason there is none.
//  Xcode only (Core Image, a window scene). The simulator has no camera: the frames are drawn here.

import AVFoundation
import CoreImage
import Testing
import UIKit

@testable import AskRelay

/// The photo path, from a frame of the sensor to the JPEG the model gets.
struct CameraTests {
    private let context = CIContext()

    /// The four ways to hold the phone: where the sensor puts the red quarter, and the angle of the preview.
    ///
    /// The scene's top-left quarter is red. This is where the sensor puts it (0 or 1 across and up, as Core
    /// Image counts), because the sensor sees upright with the charging port on the right.
    private static let held: [(UIInterfaceOrientation, across: CGFloat, up: CGFloat, angle: CGFloat)] = [
        (.landscapeRight, 0, 1, 0),
        (.portrait, 0, 0, 90),
        (.landscapeLeft, 1, 0, 180),
        (.portraitUpsideDown, 1, 1, 270),
    ]

    /// Held any of the four ways, the photo stands upright and has the shape of the preview.
    ///
    /// It runs once for each way to hold the phone, with a frame that `frame` has drawn as the sensor would see the
    /// scene. `cameraTurn` gives the turn, and `CameraController.jpeg`, which needs no camera, makes the photo out of
    /// both. `redQuarters` then looks for the red corner: top left means that the photo was turned the right way. The
    /// proportions of the sides show that it was cut to the shape of the preview.
    ///
    /// - Parameters:
    ///   - held: `UIInterfaceOrientation`, how the screen is held.
    ///   - across: `CGFloat`, where the sensor puts the red quarter: 0 left, 1 right.
    ///   - up: `CGFloat`, the same: 0 bottom, 1 top.
    ///   - angle: `CGFloat`, how far the preview turns, in degrees. The photo must turn by the same.
    @Test(arguments: held)
    func thePhotoIsUprightAndCutLikeThePreview(
        held: UIInterfaceOrientation, across: CGFloat, up: CGFloat, angle: CGFloat
    ) throws {
        #expect(held.cameraTurn.angle == angle)
        let jpeg = CameraController.jpeg(
            from: Self.frame(across: across, up: up), upright: held.cameraTurn.frame,
            maxLongEdge: 1568, quality: 0.7, visibleAspect: 1.4, context: context)
        let photo = try #require(jpeg.flatMap { CIImage(data: $0) })
        #expect(abs(photo.extent.width / photo.extent.height - 1.4) < 0.03)
        #expect(redQuarters(photo) == ["top left"])
    }

    /// After each real turn of the screen the photo stands upright again.
    ///
    /// From one landscape straight to the other too: that flip changes no size, so no layout pass follows it.
    ///
    /// A `PreviewView` hangs in a real window of the running app, watches how the screen is held and tells the
    /// `CameraController`. The test plays the camera: it hands a drawn frame to `captureOutput`, which the system would
    /// call for each frame, and then asks iOS to turn the screen. The turn takes a while and reaches the view on the
    /// main actor, where the test runs too. So the test sleeps in short steps and takes a new photo after each of them,
    /// until the red corner is where it belongs.
    @MainActor
    @Test(.enabled("an iPad may refuse to turn for an app") { await UIDevice.current.userInterfaceIdiom == .phone })
    func thePhotoFollowsTheScreenWhenItTurns() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let camera = CameraController()
        let view = CameraPreview.PreviewView()
        view.camera = camera
        let window = UIWindow(windowScene: scene)
        window.addSubview(view)
        let output = AVCaptureVideoDataOutput()
        let connection = AVCaptureConnection(inputPorts: [], output: output)
        for (mask, turn) in [
            (UIInterfaceOrientationMask.landscapeRight, Self.held[0]), (.landscapeLeft, Self.held[2]),
            (.portrait, Self.held[1]),
        ] {
            camera.captureOutput(
                output, didOutput: try sample(Self.frame(across: turn.across, up: turn.up)), from: connection)
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { Issue.record($0) }
            var red: [String] = []
            for _ in 0..<60 where red != ["top left"] {  // the turn is animated: up to 6 s on a busy Mac
                try await Task.sleep(for: .milliseconds(100))
                let jpeg = camera.snapshotJPEG(maxLongEdge: 1568, quality: 0.7, visibleAspect: nil)
                red = redQuarters(try #require(jpeg.flatMap { CIImage(data: $0) }))
            }
            #expect(red == ["top left"], "\(turn.0.rawValue)")
        }
    }

    /// The shutter in each state of the camera.
    ///
    /// Access denied: nothing happens. No camera: the demo question. Ready, but no frame yet: the reason.
    ///
    /// `PhotoTaker.shoot` stands between the button and the app model: it asks `AppModel.shutter` whether a photo may
    /// be taken now, and brings back the photo or the reason why there is none. The model comes from the `Bench` of the
    /// other tests and shows the photo for review, because it asks for a confirmation unless somebody has switched that
    /// off. Only the last case takes time. There the frame is fetched beside the main actor, and the test waits until
    /// the model has left `capturing`.
    @MainActor
    @Test func theShutterHandsOverThePhotoOrTheReason() async throws {
        let bench = Bench()
        let (model, _) = bench.signedIn()
        let camera = CameraController()
        let taker = PhotoTaker(model: model)
        taker.shoot(with: camera, in: .denied, visible: .zero)
        #expect(model.capture.phase == .aiming)

        taker.shoot(with: camera, in: .noCamera, visible: .zero)
        let photo = try #require(model.capture.pages.first.flatMap { UIImage(data: $0) })
        #expect(model.capture.phase == .reviewing && photo.size == CGSize(width: 1170, height: 900))

        model.discardPages()
        taker.shoot(with: camera, in: .ready, visible: CGSize(width: 4, height: 3))
        #expect(model.capture.phase == .capturing)
        for _ in 0..<100 where model.capture.phase == .capturing { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.capture.phase == .aiming && model.notice == .capture(.noFrame))
    }

    // MARK: Frames and photos

    /// A white 400 × 300 frame, one quarter red.
    ///
    /// The simulator has no camera, so the tests draw what the sensor would deliver. `held` says for each way to hold
    /// the phone where the top left corner of the scene ends up in it. One test gives the frame straight to
    /// `CameraController.jpeg`, the other one packs it with `sample` first.
    ///
    /// - Parameters:
    ///   - across: `CGFloat`, 0 for a quarter on the left, 1 on the right.
    ///   - up: `CGFloat`, 0 for a quarter at the bottom, 1 at the top.
    /// - Returns: `CIImage`.
    private static func frame(across: CGFloat, up: CGFloat) -> CIImage {
        let size = CGRect(x: 0, y: 0, width: 400, height: 300)
        let quarter = CGRect(x: across * 200, y: up * 150, width: 200, height: 150)
        return CIImage(color: .red).cropped(to: quarter).composited(over: CIImage(color: .white).cropped(to: size))
    }

    /// Wraps a frame the way the camera delivers one, so that `captureOutput` can be called by hand.
    ///
    /// `thePhotoFollowsTheScreenWhenItTurns` calls it before each turn and gives the result to `captureOutput`. That
    /// keeps only the newest frame, and `snapshotJPEG` later makes the photo of it, as with a real camera. The time
    /// stamp stays empty, because nobody on this way reads it.
    ///
    /// - Parameter image: `CIImage`, 400 × 300.
    /// - Returns: `CMSampleBuffer`, with the frame drawn into its pixels.
    /// - Throws: `ExpectationFailedError` when the system makes no buffer.
    private func sample(_ image: CIImage) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 400, 300, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &pixels)
        let buffer = try #require(pixels)
        context.render(image, to: buffer)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo.invalid
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: try #require(format),
            sampleTiming: &timing, sampleBufferOut: &sample)
        return try #require(sample)
    }

    /// Looks at the middle pixel of each quarter of a photo.
    ///
    /// Both tests that look at a photo end with it. It draws single pixels out of the finished JPEG and calls one red
    /// when there is much red and little green in it, because a JPEG never gives the colours back exactly. When the
    /// list does not say "top left" alone, the photo was turned the wrong way.
    ///
    /// - Parameter photo: `CIImage`.
    /// - Returns: `[String]`, the quarters that are red. An upright photo gives "top left" alone.
    private func redQuarters(_ photo: CIImage) -> [String] {
        let quarters = [
            ("top left", 0.25, 0.75), ("top right", 0.75, 0.75), ("bottom left", 0.25, 0.25),
            ("bottom right", 0.75, 0.25),
        ]
        return quarters.filter { _, x, y in
            var pixel = [UInt8](repeating: 0, count: 4)
            let spot = CGRect(
                x: (photo.extent.width * x).rounded(), y: (photo.extent.height * y).rounded(), width: 1, height: 1)
            context.render(
                photo, toBitmap: &pixel, rowBytes: 4, bounds: spot, format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return pixel[0] > 200 && pixel[1] < 80
        }.map(\.0)
    }
}
