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
    private var caption: String? {
        if model.capture.phase == .reviewing {
            return model.capture.canAddPage ? nil : "A question can have \(CaptureFlow.maxPages) pages at most."
        }
        return model.settings.confirmBeforeSending ? nil : "Photos are sent as soon as they are taken."
    }

    // MARK: The pages

    /// Above the row, only while there are pages: with a photo on screen, take it again or add one;
    /// while the camera aims for one more page, the way back to those already taken.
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
    private var libraryButton: some View {
        // The label closure of PhotosPicker cannot read the view's state: constants only.
        PhotosPicker(selection: $photoItem, matching: .images) {
            Label("Choose a photo from the library", systemImage: "photo.on.rectangle")
        }
        .buttonStyle(RoundButtonStyle())
        .disabled(!canShoot)
    }

    /// The photo button. Grey also while the camera is not there.
    private var shutterButton: some View {
        Button(shutterLabel, systemImage: "camera.fill", action: shoot)
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(!canShoot || !shutterWorks)
    }

    /// Its title, which only VoiceOver reads: it says whether the tap sends the photo too.
    private var shutterLabel: String {
        model.settings.confirmBeforeSending ? "Take photo" : "Take photo and send"
    }

    /// The shutter and the library are live while the camera aims.
    private var canShoot: Bool {
        model.capture.phase == .aiming
    }

    /// The check mark: the photo is good, it goes to the relay.
    private var sendButton: some View {
        Button(model.sendLabel, systemImage: "checkmark") { model.sendPages() }
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(model.capture.phase != .reviewing)
    }

    /// The camera's light, on or off. Grey when there is none, and until the camera has run once.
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
