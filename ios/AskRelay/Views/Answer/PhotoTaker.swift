//  PhotoTaker.swift — from a tap to a JPEG: the camera's newest frame, the demo question where there is
//  no camera, or a photo from the library.

import PhotosUI
import SwiftUI
import UIKit

/// Makes the photo the model asks for. The model says whether a photo may be taken now; the photo then
/// goes back to it, and the model shows it for review or sends it at once, as the setting says.
@MainActor
struct PhotoTaker {
    let model: AppModel

    /// The long edge of the photo in pixels, from Settings.
    private var edge: CGFloat {
        CGFloat(model.settings.maxLongEdge)
    }

    /// Takes the photo for a tap on the shutter: the newest frame of the camera.
    ///
    /// Without a camera it is the demo question instead. Nothing happens when the shutter does not work
    /// (`CameraState.shutterWorks`), or when the model says it is not the time.
    ///
    /// - Parameters:
    ///   - camera: `CameraController`.
    ///   - state: `CameraState`, what the camera shows now.
    ///   - visible: `CGSize`, the picture on screen: the photo is cut to the same shape.
    func shoot(with camera: CameraController, in state: CameraState, visible: CGSize) {
        guard state.shutterWorks, model.shutter() else { return }
        let edge = edge
        guard state == .ready else {
            handOver(DemoQuestionView.photo(maxLongEdge: edge), otherwise: .unreadablePhoto)
            return
        }
        let aspect: CGFloat? = visible.height > 0 ? visible.width / visible.height : nil
        Task {
            // Scaling and JPEG-encoding the newest frame takes tens of milliseconds: not on the main actor.
            let jpeg = await Task.detached(priority: .userInitiated) {
                camera.snapshotJPEG(maxLongEdge: edge, quality: 0.7, visibleAspect: aspect)
            }.value
            handOver(jpeg, otherwise: .noFrame)
        }
    }

    /// Takes a photo from the library, which then goes the same way as one from the camera.
    ///
    /// Nothing happens when the model says it is not the time.
    ///
    /// - Parameter item: `PhotosPickerItem`, what the user picked.
    func use(_ item: PhotosPickerItem) {
        guard model.shutter() else { return }
        let edge = edge
        Task {
            let data = try? await item.loadTransferable(type: Data.self)
            let image = data.flatMap { UIImage(data: $0) }
            handOver(image.flatMap { jpegForUpload($0, maxLongEdge: edge) }, otherwise: .unreadablePhoto)
        }
    }

    /// Gives the model its photo, or the reason there is none.
    ///
    /// - Parameters:
    ///   - jpeg: `Data?`, the photo.
    ///   - problem: `CaptureFlow.Problem`, what to say without one.
    private func handOver(_ jpeg: Data?, otherwise problem: CaptureFlow.Problem) {
        if let jpeg {
            model.photoTaken(jpeg)
        } else {
            model.photoFailed(problem)
        }
    }
}
