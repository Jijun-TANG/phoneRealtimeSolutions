//  Camera.swift — one tap = capture. The newest video frame is always in memory, so "taking
//  the photo" is just scaling and JPEG-encoding it (tens of milliseconds, no shutter delay).

import AVFoundation
import CoreImage
import SwiftUI
import UIKit

final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "askrelay.camera")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?  // guarded by `lock`
    private let context = CIContext(options: [.cacheIntermediates: false])

    /// True when this device has a back camera (false in the simulator).
    static var hasCamera: Bool {
        AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
    }

    /// Asks for permission if needed, configures once, starts. Returns false when there is no usable camera.
    func start() async -> Bool {
        guard Self.hasCamera, await AVCaptureDevice.requestAccess(for: .video) else { return false }
        return await withCheckedContinuation { continuation in
            queue.async {
                if self.session.inputs.isEmpty, !self.configure() {
                    continuation.resume(returning: false)
                    return
                }
                if !self.session.isRunning { self.session.startRunning() }
                continuation.resume(returning: true)
            }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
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
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90  // upright frames for a phone held in portrait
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

    /// The newest frame, cropped to what the preview shows (`visibleAspect` = width / height),
    /// scaled so its long edge is at most `maxLongEdge`, as JPEG. Safe to call from any thread.
    func snapshotJPEG(maxLongEdge: CGFloat, quality: CGFloat, visibleAspect: CGFloat?) -> Data? {
        lock.lock()
        let buffer = latest
        lock.unlock()
        guard let buffer else { return nil }
        return Self.jpeg(from: CIImage(cvPixelBuffer: buffer), maxLongEdge: maxLongEdge, quality: quality,
                         visibleAspect: visibleAspect, context: context)
    }

    static func jpeg(from source: CIImage, maxLongEdge: CGFloat, quality: CGFloat, visibleAspect: CGFloat?,
                     context: CIContext) -> Data? {
        var image = source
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

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        if let connection = view.previewLayer.connection, connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
