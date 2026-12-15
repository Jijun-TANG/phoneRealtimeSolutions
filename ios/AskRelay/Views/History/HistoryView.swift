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
    ///
    /// `body` chooses between `searchRows` and `sessionRows` with it, so the list changes at the first letter. The
    /// request comes later: `body` waits until the typing has paused for 350 milliseconds, and then calls
    /// `AppModel.search`. `HistoryState` has a value with the same name and another meaning: there it says that a
    /// search is under way.
    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: Sessions

    /// The past sessions. Before them what there is to say: loading, a failure, or that the relay keeps only the
    /// current one.
    ///
    /// `body` shows them while the search field is empty. `AppModel.reloadHistory` fills them: it runs when the list
    /// appears, when the user pulls it down, and on "Try again". The Python relay answers that request,
    /// `GET /v1/sessions`. A device in Relay mode does not know it, nor does the `RelayCore` of direct mode, and the
    /// app then asks for the current session alone. A tap on a row opens `SessionDetailView` with the id of that
    /// session.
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
                Text("No history is kept here: only the session in progress can be shown.")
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
    ///
    /// They replace `sessionRows` as soon as something is typed. `AppModel.search` fills them from `GET /v1/search`,
    /// which looks for the meaning of the words, not for their letters. During a new search the hits of the last one
    /// stay on screen under "Searching…". A tap on a hit opens `SearchHitView`, with the review and the photo of that
    /// question.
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
    ///
    /// `body` writes it as the first line of the row. Both texts went to the relay when `AppModel.ensureSession` opened
    /// the session: the subject as the user had typed it in `LLMSettingsView`, and the kind of device, such as iPhone.
    private var title: String {
        if let subject = session.subject, !subject.isEmpty { return subject }
        return session.deviceLabel.isEmpty ? "Session" : session.deviceLabel
    }

    /// "12 questions · 5 of 6 photos answered in time · median 3.2 s", the median being the time to the answer.
    ///
    /// It is the last line of the row. The relay's database has done the counting: the numbers come with the list, in
    /// `SessionSummary`, and are only written out here, with `Shown.count` and `Shown.seconds`. A photo means one ask
    /// in this line, however many pages it had. A session without any answer has no median, and the line ends before
    /// it.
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
