//  QuestionPhoto.swift — the photo a past question was read from, on demand.

import SwiftUI
import UIKit

/// The photo of a past question, loaded when asked for: the route needs the token, so the model
/// fetches the bytes. ponytail: the relay keeps one image route per question and it returns the
/// first page of the ask; a `page` parameter on that route would show the others.
struct QuestionPhoto: View {
    let model: AppModel
    let questionID: UUID
    @State private var image: UIImage?
    @State private var isLoading = false
    @State private var hasFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: Theme.Radius.control))
                    .accessibilityLabel("Photo of the question")
                Text("The first page of the photo.").font(.caption).foregroundStyle(Theme.soft)
            } else if isLoading {
                ProgressView("Loading the photo…")
            } else {
                Button("Show the photo", systemImage: "photo") { load() }
                    .buttonStyle(.borderless)
                if hasFailed {
                    FormNote(text: "The photo could not be loaded. The relay may no longer keep it.", kind: .warning)
                }
            }
        }
    }

    /// Fetches the photo. When there is none to show, the button comes back with a sentence under it.
    ///
    /// It runs when the user taps "Show the photo" under a past question, in `PastAskSection` or in `SearchHitView`.
    /// Before that tap nothing is fetched. While the request is on its way `body` shows a spinner in the place of the
    /// button, so it cannot be tapped twice. `AppModel.photo` asks the relay for `GET /v1/questions/{id}/image`, and
    /// the Python relay takes the JPEG out of the photo store.
    private func load() {
        isLoading = true
        hasFailed = false
        Task {
            let data = await model.photo(for: questionID)
            image = data.flatMap { UIImage(data: $0) }
            hasFailed = image == nil
            isLoading = false
        }
    }
}
