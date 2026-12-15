//  DemoQuestionView.swift — the question that stands in for the camera where there is none.

import SwiftUI

/// The scene the simulator "photographs": a QCM question as printed, the kind the app is built for.
struct DemoQuestionView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text("Question 7").font(.caption.weight(.semibold)).fontDesign(.default).foregroundStyle(Theme.soft)
            Text("Quelle est la capitale de l'Australie ?").font(.title3.weight(.semibold))
            ForEach(["A.  Sydney", "B.  Canberra", "C.  Melbourne", "D.  Perth"], id: \.self) {
                Text($0).font(.body)
            }
        }
        .fontDesign(.serif)
        .foregroundStyle(Theme.ink)
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(Theme.sheet)
        // A printed page: white when the phone is dark, and of one size whatever the text size.
        .environment(\.colorScheme, .light)
        .dynamicTypeSize(.large)
    }

    /// The question as a photo, for the shutter of a device without a camera.
    ///
    /// `PhotoTaker.shoot` calls it when there is no camera, as in the simulator, where `CameraArea` shows the same
    /// question in the place of the live picture. It draws the view into an image and has `jpegForUpload` make a JPEG
    /// of it, as for a photo from the library. `PhotoTaker.handOver` gives the result to `AppModel`, which cannot tell
    /// it from a real photo. `CameraTests` goes this way too: the simulator in which it runs has no camera.
    ///
    /// - Parameter maxLongEdge: `CGFloat`, the most pixels on the long edge.
    /// - Returns: `Data?`, a JPEG, nil when the picture could not be drawn.
    static func photo(maxLongEdge: CGFloat) -> Data? {
        let renderer = ImageRenderer(content: DemoQuestionView().frame(width: 390, height: 300))
        renderer.scale = 3
        return renderer.uiImage.flatMap { jpegForUpload($0, maxLongEdge: maxLongEdge) }
    }
}
