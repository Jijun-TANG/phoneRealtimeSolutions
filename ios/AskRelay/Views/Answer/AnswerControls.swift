//  AnswerControls.swift — what answer mode is driven with: one row of four buttons of one size
//  (library, photo, check mark, light), the pages of the question above it, and one line of words.

import PhotosUI
import SwiftUI

/// The controls under the cards. The model says which of them can be tapped; the screen, which holds
/// the camera, takes the photo and switches the light.
struct AnswerControls: View {
    let model: AppModel
    /// False until the camera is there.
    let shutterWorks: Bool
    let hasTorch: Bool
    let torchOn: Bool
    /// The photo picked from the library, for the screen to load.
    @Binding var photoItem: PhotosPickerItem?
    /// Goes straight into `Button(action:)`, which wants a main-actor function.
    let shoot: @MainActor () -> Void
    let switchTorch: @MainActor () -> Void

    var body: some View {
        VStack(spacing: Theme.Space.m) {
            if let caption {
                Text(caption)
                    .font(.footnote).foregroundStyle(Theme.soft)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            pagesBar
            buttonRow
        }
        .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
        .frame(maxWidth: .infinity)
        .panel(line: .top)
        // Up to the first accessibility size the stacked buttons fit under the camera on the smallest
        // iPhone; beyond it they would not, and a button cut off the screen cannot be tapped.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// One line above the buttons: why Add page is disabled, or what the shutter does. nil when neither needs saying.
    ///
    /// `body` shows it as the top line of the panel, above `pagesBar`, and leaves the line out when there is nothing to
    /// say. The first sentence goes with the grey button "Add page" in `pagesBar`: both ask `CaptureFlow.canAddPage`.
    /// The second one follows the switch "Confirm before sending" on the Settings tab, and tells the user that one tap
    /// on the photo button is enough.
    private var caption: String? {
        if model.capture.phase == .reviewing {
            return model.capture.canAddPage ? nil : "A question can have \(CaptureFlow.maxPages) pages at most."
        }
        return model.settings.confirmBeforeSending ? nil : "Photos are sent as soon as they are taken."
    }

    // MARK: The pages

    /// Above the row, only while there are pages: with a photo on screen, take it again or add one;
    /// while the camera aims for one more page, the way back to those already taken.
    ///
    /// It stands between `caption` and `buttonRow`, and comes and goes with the photos kept in `AppModel.capture`.
    /// "Retake" calls `AppModel.retakePage` and "Add page" calls `AppModel.addPage`: after either of them `CameraArea`
    /// shows the camera again. "Back to the photos taken" calls `AppModel.reviewPages`, which brings the last photo
    /// back on screen. "Discard all" calls `AppModel.discardPages`, and the bar is gone. Nothing here reaches the
    /// relay: sending is the work of `sendButton`.
    @ViewBuilder private var pagesBar: some View {
        if model.capture.phase == .reviewing {
            SideBySide {
                Button("Retake") { model.retakePage() }
                Button("Add page") { model.addPage() }
                    .disabled(!model.capture.canAddPage)
            }
        } else if !model.capture.pages.isEmpty {
            SideBySide {
                Button("Back to the photos taken") { model.reviewPages() }
                    .disabled(model.capture.phase != .aiming)
                Button("Discard all", role: .destructive) { model.discardPages() }
            }
        }
    }

    // MARK: The four buttons

    /// Always the same four, in the same places: one that has nothing to do now is grey, none moves.
    ///
    /// `body` draws it last, below `pagesBar`. The order is that of use: a photo from the library or from the camera,
    /// then the check mark, and the light at the end. With "Confirm before sending" on, the photo button turns grey at
    /// the tap, and the check mark lights up when `AppModel.photoTaken` has put the photo under review.
    private var buttonRow: some View {
        HStack(spacing: 0) {
            Group {
                libraryButton
                shutterButton
                sendButton
                torchButton
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: 420)  // an iPad is wide: the four stay together
    }

    /// A photo from the library in place of one taken now. It works without a camera too.
    ///
    /// `PhotosPicker` is a button that opens iOS's own photo chooser. The choice lands in `photoItem`, which belongs to
    /// `AnswerView`: `AnswerView.live` sees it change and hands it to `PhotoTaker.use`. From there the photo goes the
    /// same way as one from the camera. Like the photo button, this one is grey while `canShoot` is false.
    private var libraryButton: some View {
        // The label closure of PhotosPicker cannot read the view's state: constants only.
        PhotosPicker(selection: $photoItem, matching: .images) {
            Label("Choose a photo from the library", systemImage: "photo.on.rectangle")
        }
        .buttonStyle(RoundButtonStyle())
        .disabled(!canShoot)
    }

    /// The photo button. Grey also while the camera is not there.
    ///
    /// The tap runs `AnswerView.shoot`, which goes through `PhotoTaker.shoot` to `AppModel.shutter`. From that moment
    /// `canShoot` is false, so the button stays grey while the photo is made and while it is under review, and no
    /// second photo can come in between. `shutterWorks` follows the state of the camera, which `AnswerView.activate`
    /// finds out when the screen opens.
    private var shutterButton: some View {
        Button(shutterLabel, systemImage: "camera.fill", action: shoot)
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(!canShoot || !shutterWorks)
    }

    /// Its title, which only VoiceOver reads: it says whether the tap sends the photo too.
    ///
    /// `shutterButton` takes it as its title, and `RoundButtonStyle` keeps the words off the screen. VoiceOver is the
    /// screen reader of iOS. `AppModel.shutter` looks at the same setting when the tap comes, so what is said is also
    /// what happens.
    private var shutterLabel: String {
        model.settings.confirmBeforeSending ? "Take photo" : "Take photo and send"
    }

    /// The shutter and the library are live while the camera aims.
    ///
    /// `libraryButton` and `shutterButton` turn grey with it. It changes with the step in `AppModel.capture`: false
    /// from the tap on, true again once the photo has been sent, dropped or kept as a page. The grey only shows what is
    /// possible: `AppModel.shutter` checks the step once more when a tap comes, and that check decides.
    private var canShoot: Bool {
        model.capture.phase == .aiming
    }

    /// The check mark: the photo is good, it goes to the relay.
    ///
    /// It lights up when `AppModel.photoTaken` has put a photo under review. A tap calls `AppModel.sendPages`, which
    /// makes one ask of all the pages. That ask goes to the relay at once, as `POST /v1/sessions/{id}/asks`, or stands
    /// in line while an earlier one still waits for its answer. Its new card at the top of `AnswerView.results` says
    /// which. The camera is live again right away, so the next question can be photographed meanwhile.
    private var sendButton: some View {
        Button(model.sendLabel, systemImage: "checkmark") { model.sendPages() }
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(model.capture.phase != .reviewing)
    }

    /// The camera's light, on or off. Grey when there is none, and until the camera has run once.
    ///
    /// The tap runs `AnswerView.switchTorch`. The symbol changes only when the camera has said that the light is on,
    /// not with the tap itself. `hasTorch` and `torchOn` both belong to `AnswerView`: `AnswerView.activate` finds out
    /// whether there is a light, and `AnswerView.deactivate` sets `torchOn` back when the screen is left.
    private var torchButton: some View {
        Button(
            torchOn ? "Turn the light off" : "Turn the light on",
            systemImage: torchOn ? "flashlight.on.fill" : "flashlight.off.fill",
            action: switchTorch
        )
        .buttonStyle(RoundButtonStyle())
        .disabled(!hasTorch)
    }
}
