//  CameraTests.swift — a camera frame becomes an upright photo, cut like the preview, however the phone is held.
//  Xcode only (Core Image, a window scene). The simulator has no camera: the frames are drawn here.

import AVFoundation
import CoreImage
import Testing
import UIKit
@testable import AskRelay

struct CameraTests {
    private let context = CIContext()

    /// The scene's top-left quarter is red. This is where the sensor puts it (0 or 1 across and up, as Core
    /// Image counts), because the sensor sees upright with the charging port on the right.
    private static let held: [(UIInterfaceOrientation, across: CGFloat, up: CGFloat, angle: CGFloat)] = [
        (.landscapeRight, 0, 1, 0),
        (.portrait, 0, 0, 90),
        (.landscapeLeft, 1, 0, 180),
        (.portraitUpsideDown, 1, 1, 270),
    ]

    @Test(arguments: held)
    func thePhotoIsUprightAndCutLikeThePreview(held: UIInterfaceOrientation, across: CGFloat, up: CGFloat, angle: CGFloat) throws {
        #expect(held.cameraTurn.angle == angle)
        let jpeg = CameraController.jpeg(from: Self.frame(across: across, up: up), upright: held.cameraTurn.frame,
                                         maxLongEdge: 1568, quality: 0.7, visibleAspect: 1.4, context: context)
        let photo = try #require(jpeg.flatMap { CIImage(data: $0) })
        #expect(abs(photo.extent.width / photo.extent.height - 1.4) < 0.03)
        #expect(redQuarters(photo) == ["top left"])
    }

    /// The screen turns for real, from one landscape straight to the other too: that flip changes no size.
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
        for (mask, turn) in [(UIInterfaceOrientationMask.landscapeRight, Self.held[0]), (.landscapeLeft, Self.held[2]), (.portrait, Self.held[1])] {
            camera.captureOutput(output, didOutput: try sample(Self.frame(across: turn.across, up: turn.up)), from: connection)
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

    // MARK: Frames and photos

    /// A white 400 × 300 frame, one quarter red.
    private static func frame(across: CGFloat, up: CGFloat) -> CIImage {
        let size = CGRect(x: 0, y: 0, width: 400, height: 300)
        let quarter = CGRect(x: across * 200, y: up * 150, width: 200, height: 150)
        return CIImage(color: .red).cropped(to: quarter).composited(over: CIImage(color: .white).cropped(to: size))
    }

    private func sample(_ image: CIImage) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 400, 300, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        let buffer = try #require(pixels)
        context.render(image, to: buffer)
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo.invalid
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: try #require(format),
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        return try #require(sample)
    }

    private func redQuarters(_ photo: CIImage) -> [String] {
        let quarters = [("top left", 0.25, 0.75), ("top right", 0.75, 0.75), ("bottom left", 0.25, 0.25), ("bottom right", 0.75, 0.25)]
        return quarters.filter { _, x, y in
            var pixel = [UInt8](repeating: 0, count: 4)
            let spot = CGRect(x: (photo.extent.width * x).rounded(), y: (photo.extent.height * y).rounded(), width: 1, height: 1)
            context.render(photo, toBitmap: &pixel, rowBytes: 4, bounds: spot, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return pixel[0] > 200 && pixel[1] < 80
        }.map(\.0)
    }
}
