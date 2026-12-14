//  HistoryView.swift — the History tab: past sessions, newest first, and a search over past
//  questions. A session opens its questions; a search hit opens that question's review.

import SwiftUI

/// The History tab.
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

    /// Whether something is typed in the search field: the questions found then replace the sessions.
    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Sessions

    /// The past sessions. Before them what there is to say: loading, a failure, or that the relay keeps only the
    /// current one.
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

    /// The questions found, each with its answer and its date, or why there are none.
    @ViewBuilder private var searchRows: some View {
        if model.history.isSearching {
            ProgressView("Searching…")
        }
        if let message = model.history.searchMessage {
            FormNote(text: message, kind: model.history.searchFailure == nil ? .info : .warning)
        }
        ForEach(model.history.hits) { hit in
            NavigationLink(value: hit) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(hit.questionText).fontDesign(.serif).lineLimit(3)
                    Text("Answer: \(hit.review.answerText)")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                    Text(Shown.date(hit.createdAt)).font(.caption).foregroundStyle(Theme.soft)
                }
                .foregroundStyle(Theme.ink)
            }
        }
    }
}

/// One session in the list: when, about what, how it went.
private struct SessionRow: View {
    let session: SessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(title).font(.headline)
            Text(Shown.date(session.startedAt)).font(.subheadline).foregroundStyle(Theme.soft)
            Text(numbers).font(.caption.monospacedDigit()).foregroundStyle(Theme.soft)
        }
        .foregroundStyle(Theme.ink)
        .accessibilityElement(children: .combine)
    }

    /// The subject when the session has one, else the device that asked.
    private var title: String {
        if let subject = session.subject, !subject.isEmpty { return subject }
        return session.deviceLabel.isEmpty ? "Session" : session.deviceLabel
    }

    /// "12 questions · 5 of 6 photos answered in time · median 3.2 s", the median being the time to the answer.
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
