//  TryAgainSheet.swift — Try again on a question that failed: a field for words that may help the model, then Send.
//  A sheet and not an alert: the field of an alert shows the last few words of a long text, and cuts large letters.

import SwiftUI

/// The pop-up of Try again. With nothing in the field the question is asked as it was.
struct TryAgainSheet: View {
    /// What the field holds. It opens with the words of the last try.
    @State var words: String
    /// Gets the words as typed.
    let send: (String) -> Void
    @FocusState private var isTyping: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // Not in a form, where a long text grows under the keyboard. Here the field ends above it, and scrolls.
            TextField("Optional", text: $words, axis: .vertical)
                .focused($isTyping)
                .accessibilityLabel("Words for the model, optional")
                .padding(Theme.Space.m)
                .card()
                .padding(Theme.Space.m)
                .frame(maxHeight: .infinity, alignment: .top)
                .navigationTitle("Tell the model")  // what the field is for, also once it is filled
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Send") {
                            send(words)
                            dismiss()
                        }
                    }
                }
        }
        .presentationDetents([.medium])
        .presentationBackground(Theme.paper)  // the system's lets the card shine through the words
        .onAppear { isTyping = true }
    }
}
