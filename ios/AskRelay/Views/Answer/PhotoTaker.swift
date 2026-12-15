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
    ///
    /// `shoot` and `use` read it once, when `AppModel.shutter` has agreed to a photo, and keep that number for the
    /// photo in hand. The user chooses it as "Photo size" on the Settings tab.
    private var edge: CGFloat {
        CGFloat(model.settings.maxLongEdge)
    }

    /// Takes the photo for a tap on the shutter: the newest frame of the camera.
    ///
    /// Without a camera it is the demo question instead. Nothing happens when the shutter does not work
    /// (`CameraState.shutterWorks`), or when the model says it is not the time.
    ///
    /// `AnswerView.shoot` calls it at each tap on the photo button. `AppModel.shutter` is asked first: it moves the
    /// capture one step on, which turns the photo buttons grey, so a second tap cannot start a second photo. Everything
    /// on screen happens on the main actor, so the JPEG is made in a task beside it, and the screen does not freeze
    /// meanwhile. The camera goes on delivering frames all the time: `CameraController.snapshotJPEG` picks the newest
    /// one under a lock, so that the two cannot collide. Back on the main actor, `handOver` gives the result to
    /// `AppModel`.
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
    /// `AnswerView.live` calls it when the user has chosen a photo in the library. `AppModel.shutter` is asked first
    /// here too, so the photo buttons are grey while the photo is being loaded. The loading waits in a task, without
    /// holding up the screen. Then `jpegForUpload` scales the picture to the chosen size, and `handOver` gives it to
    /// `AppModel`, or says that the photo could not be read.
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
    /// Both ways to a photo end here: `shoot` and `use` call it last, on the main actor, after `AppModel.shutter` has
    /// said yes. With a photo, `AppModel.photoTaken` puts it under review or sends it at once, depending on how
    /// "Confirm before sending" was set at the tap. Without one, `AppModel.photoFailed` goes back to where the user
    /// was, and `NoticeBanner` shows the reason.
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
