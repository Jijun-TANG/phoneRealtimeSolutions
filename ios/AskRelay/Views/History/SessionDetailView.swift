//  SessionDetailView.swift — one past session: each ask, how fast the answer came, the
//  question reviews, and the photo on demand.

import SwiftUI

/// One past session, as the relay keeps it.
struct SessionDetailView: View {
    @Bindable var model: AppModel
    let sessionID: UUID

    var body: some View {
        List {
            if let failure = model.history.detailFailures[sessionID] {
                Section {
                    FormNote(text: failure.text, kind: .warning)
                    Button("Try again") { model.loadSession(sessionID) }
                }
            }
            if let detail = model.history.details[sessionID] {
                rows(detail)
            } else if model.history.detailFailures[sessionID] == nil {
                ProgressView("Loading the session…")
            }
        }
        .navigationTitle("Session")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: sessionID) { await model.loadSession(sessionID).value }
        .refreshable { await model.loadSession(sessionID).value }
    }

    /// Lists the session: what it was about, then one section for each ask.
    ///
    /// `body` calls it when `AppModel.loadSession` has put the session into `AppModel.history`. That request runs when
    /// the screen opens and when the list is pulled down; the rows from before stay on screen until the new ones are
    /// there. Each ask becomes a `PastAskSection`, in the order the relay sends them. "Photos sent" counts the asks,
    /// whatever the number of their pages.
    ///
    /// - Parameter detail: `SessionDetail`.
    /// - Returns: `some View`.
    @ViewBuilder private func rows(_ detail: SessionDetail) -> some View {
        Section {
            if let subject = detail.session.subject, !subject.isEmpty {
                LabeledContent("Subject", value: subject)
            }
            if let started = detail.session.startedAt {
                LabeledContent("Started", value: Shown.date(started))
            }
            LabeledContent("Photos sent", value: String(detail.asks.count))
        }
        if detail.asks.isEmpty {
            Text("No question was asked in this session.").foregroundStyle(Theme.soft)
        }
        ForEach(detail.asks) { ask in
            PastAskSection(model: model, ask: ask)
        }
    }
}

/// One stored ask: its outcome in words, its questions, its photo.
private struct PastAskSection: View {
    let model: AppModel
    let ask: PastAsk

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if let usedMs = ask.ttfaMs, let limitS = ask.deadlineS {
                    // By the two numbers, as the relays decide it: an ask whose review failed is "failed",
                    // and its answer can have come late all the same.
                    DeadlineBar(usedMs: usedMs, limitS: limitS, isLate: Double(usedMs) > limitS * 1000)
                }
                Text(outcome).font(.subheadline.monospacedDigit()).foregroundStyle(Theme.soft)
            }
            ForEach(questions) { question in
                QuestionReview(question: question, number: questions.count > 1 ? question.index : nil)
                    .listRowInsets(EdgeInsets())  // the margin line runs to the edges of the sheet
            }
            if questions.isEmpty {
                ForEach(ask.issues, id: \.self) { issue in
                    FormNote(text: issue, kind: .warning)
                }
            }
            if let first = questions.first {
                QuestionPhoto(model: model, questionID: first.id)
            }
        } header: {
            Text(header)
        }
    }

    /// What was read in the photo, empty when the ask failed.
    ///
    /// `body` builds the rest of the section on it: a `QuestionReview` for each question, and a `QuestionPhoto` that
    /// asks for its picture with the id of the first one. When the list is empty, the relay's reasons stand there
    /// instead, and there is no photo to show.
    private var questions: [Question] {
        ask.questions ?? []
    }

    /// When it was asked, or "Photo" from a relay that does not say.
    ///
    /// `body` writes it over the section, so that the asks of one session can be told apart. The Mac relays send the
    /// moment with every ask, a device in Relay mode does not.
    private var header: String {
        guard let date = ask.createdAt else { return "Photo" }
        return Shown.date(date)
    }

    private static let statusWords = [
        "answered": "Answered in time",
        "late": "Answered late",
        "refused": "The model refused to answer",
        "failed": "No answer: the ask failed",
        "pending": "No answer yet",
    ]

    /// How it ended, in a line: "Answered in time · answer in 3.2 s · limit 10 s · claude-opus-5-5".
    ///
    /// `body` puts it under the `DeadlineBar`. All of it comes from what the relay has stored about this ask. The time
    /// is the relay's own, and a little shorter than the large one on the card of the Answer tab, which the phone
    /// measured from the tap on. A status that `statusWords` does not know is shown as the relay wrote it.
    private var outcome: String {
        var parts = [Self.statusWords[ask.status] ?? ask.status]
        if let ms = ask.ttfaMs {
            parts.append("answer in \(Shown.seconds(ms: Double(ms)))")
        }
        if let limit = ask.deadlineS {
            parts.append(String(format: "limit %g s", limit))
        }
        if let name = ask.model, !name.isEmpty {
            parts.append(name)
        }
        return parts.joined(separator: " · ")
    }
}
