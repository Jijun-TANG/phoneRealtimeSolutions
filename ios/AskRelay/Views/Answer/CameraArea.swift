//  CameraArea.swift — the picture of answer mode: the live camera, or the photo under review, with the
//  relay's status over it and the page number under it.

import SwiftUI
import UIKit

/// The picture. The screen starts and stops the camera; this only shows what it is given.
struct CameraArea: View {
    let model: AppModel
    let camera: CameraController
    let state: CameraState
    /// The photo under review, already decoded.
    let reviewImage: UIImage?
    /// The size of the picture on screen: the photo is cut to what was visible.
    @Binding var size: CGSize

    var body: some View {
        ZStack(alignment: .top) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            RelayStatusBar(model: model)
        }
        .onGeometryChange(for: CGSize.self) {
            $0.size
        } action: {
            size = $0
        }
        .overlay(alignment: .bottom) { pageCaption }
        .clipped()
        // Black beside the notch too, when the phone is on its side. Not under the tab bar: its labels would vanish.
        .background(Color.black, ignoresSafeAreaEdges: .horizontal)
    }

    /// The photo under review, the live picture, or what stands in for it.
    ///
    /// `body` puts it at the back, with `RelayStatusBar` over its upper edge and `pageCaption` over the lower one. Two
    /// values decide what it is: the step in `AppModel.capture`, and the state of the camera, which
    /// `AnswerView.activate` has found out. When `AppModel.photoTaken` puts a photo under review, that photo takes the
    /// place of the live picture, and after the check mark, "Retake" or "Add page" the camera is back. `CameraPreview`
    /// and `PhotoTaker` use the same `CameraController`, so what is seen here is what the next photo shows.
    @ViewBuilder private var picture: some View {
        if model.capture.phase == .reviewing, let reviewImage {
            Image(uiImage: reviewImage)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("The photo you took")
        } else if state == .ready {
            CameraPreview(camera: camera)
                .accessibilityLabel("Camera")
        } else if state == .noCamera {
            DemoQuestionView()  // no camera (simulator): a built-in question stands in for the scene
        } else if state == .denied {
            Image(systemName: "video.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(.white)
                .accessibilityHidden(true)  // the words are in the card below
        } else {
            ProgressView()
                .tint(.white)
                .accessibilityLabel("Starting the camera")
        }
    }

    /// "Page 2 of 4": which page of the question the picture is, once there is more than one.
    ///
    /// `body` lays it over the lower edge of the picture, on a `plate`, so that it can be read on any photo. The number
    /// comes from `pageNumber`, and without one there is no caption. With each round of photo button and "Add page" the
    /// number goes up, as far as `CaptureFlow.maxPages`.
    @ViewBuilder private var pageCaption: some View {
        if let page = pageNumber {
            Text("Page \(page) of \(CaptureFlow.maxPages)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.ink)
                .plate()
        }
    }

    /// The number of the page on screen (under review) or about to be taken; nil for a one-page question.
    ///
    /// Only `pageCaption` reads it. It counts the photos that `AppModel.capture` keeps for the next question.
    /// `AppModel.sendPages` and `AppModel.discardPages` both leave none behind, and the caption disappears with them.
    private var pageNumber: Int? {
        let kept = model.capture.pages.count
        if model.capture.phase == .reviewing { return kept > 1 ? kept : nil }
        return kept > 0 ? kept + 1 : nil
    }
}
