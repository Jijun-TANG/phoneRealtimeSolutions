//  SearchHitView.swift — one past question found by the search.

import SwiftUI

/// A search hit: the question as it was reviewed, and its photo on demand.
struct SearchHitView: View {
    let model: AppModel
    let hit: SearchHit

    var body: some View {
        List {
            Section {
                QuestionReview(question: hit.review)
                    .listRowInsets(EdgeInsets())  // the margin line runs to the edges of the sheet
                QuestionPhoto(model: model, questionID: hit.id)
            } footer: {
                Text("Asked \(Shown.date(hit.createdAt)).")
            }
        }
        .navigationTitle("Question")
        .navigationBarTitleDisplayMode(.inline)
    }
}
