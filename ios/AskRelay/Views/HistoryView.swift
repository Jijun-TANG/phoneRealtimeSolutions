//  HistoryView.swift — the History tab: past sessions, newest first, and a search over past
//  questions. A session opens its questions; a search hit opens that question's review.

import SwiftUI

struct HistoryView: View {
    @Bindable var model: AppModel
    @State private var query = ""

    var body: some View {
        List {
            if isSearching {
                searchRows
            } else {
                sessionRows
            }
        }
        .navigationTitle("History")
        .navigationDestination(for: UUID.self) { id in
            SessionDetailView(model: model, sessionID: id)
        }
        .navigationDestination(for: SearchHit.self) { hit in
            SearchHitView(model: model, hit: hit)
        }
        .searchable(text: $query, prompt: "Search past questions")
        // Wait for a pause in the typing before asking the relay.
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { model.search(query) }
        }
        .task { await model.reloadHistory().value }
        .refreshable { await model.reloadHistory().value }
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Sessions

    @ViewBuilder private var sessionRows: some View {
        if model.history.isLoading, !model.history.isLoaded {
            ProgressView("Loading your sessions…")
        }
        if let message = model.history.message {
            Section {
                FormNote(text: message, kind: model.history.failure == nil ? .info : .warning)
                if model.history.failure != nil {
                    Button("Try again") { model.reloadHistory() }
                }
            }
        }
        if let current = model.history.current, model.history.currentSessionOnly, !current.asks.isEmpty {
            Section {
                NavigationLink(value: current.session.id) {
                    LabeledContent("Current session", value: Shown.count(current.asks.count, "photo"))
                }
            } footer: {
                Text("This relay keeps no history: only the session in progress can be shown.")
            }
        }
        ForEach(model.history.sessions) { session in
            NavigationLink(value: session.id) {
                SessionRow(session: session)
            }
        }
    }

    // MARK: Search

    @ViewBuilder private var searchRows: some View {
        if model.history.isSearching {
            ProgressView("Searching…")
        }
        if let message = model.history.searchMessage {
            FormNote(text: message, kind: model.history.searchFailure == nil ? .info : .warning)
        }
        ForEach(model.history.hits) { hit in
            NavigationLink(value: hit) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(hit.questionText).lineLimit(3)
                    Text("Answer: \(hit.review.answerText)").font(.subheadline.weight(.semibold))
                    Text(Shown.date(hit.createdAt)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// One session in the list: when, about what, how it went.
private struct SessionRow: View {
    let session: SessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(Shown.date(session.startedAt)).font(.subheadline).foregroundStyle(.secondary)
            Text(numbers).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// The subject when the session has one, else the device that asked.
    private var title: String {
        if let subject = session.subject, !subject.isEmpty { return subject }
        return session.deviceLabel.isEmpty ? "Session" : session.deviceLabel
    }

    private var numbers: String {
        var parts = [
            Shown.count(session.questions, "question"),
            "\(session.insideDeadline) of \(Shown.count(session.asks, "photo")) answered in time",
        ]
        if let median = session.p50TtfaMs {
            parts.append("median \(Shown.seconds(ms: median))")
        }
        return parts.joined(separator: " · ")
    }
}

/// A search hit: the question as it was reviewed, and its photo on demand.
private struct SearchHitView: View {
    let model: AppModel
    let hit: SearchHit

    var body: some View {
        List {
            Section {
                QuestionReview(question: hit.review)
                QuestionPhoto(model: model, questionID: hit.id)
            } footer: {
                Text("Asked \(Shown.date(hit.createdAt)).")
            }
        }
        .navigationTitle("Question")
        .navigationBarTitleDisplayMode(.inline)
    }
}
