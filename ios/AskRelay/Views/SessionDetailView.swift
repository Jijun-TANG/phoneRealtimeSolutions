//  SessionDetailView.swift — one past session: each photo sent, how fast the answer came, the
//  question reviews, and the photo on demand.

import SwiftUI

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
            Text("No question was asked in this session.").foregroundStyle(.secondary)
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
            Text(outcome).font(.subheadline).foregroundStyle(.secondary)
            ForEach(questions) { question in
                QuestionReview(question: question)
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

    private var questions: [Question] {
        ask.questions ?? []
    }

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

    /// "Answered in time · answer in 3.2 s · limit 10 s · claude-opus-5-5"
    private var outcome: String {
        var parts = [Self.statusWords[ask.status] ?? ask.status]
        if let ms = ask.ttfaMs {
            parts.append("answer in \(Shown.seconds(ms: Double(ms)))")
        }
        if let limit = ask.deadlineS {
            parts.append("limit \(Int(limit)) s")
        }
        if let name = ask.model, !name.isEmpty {
            parts.append(name)
        }
        return parts.joined(separator: " · ")
    }
}
