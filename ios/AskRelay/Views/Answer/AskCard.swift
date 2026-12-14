//  AskCard.swift — one ask on screen: its place in line, the countdown, the big answer with its time, what to do about
//  photos the relay could not store, and the review.

import SwiftUI

/// One ask, from the countdown to its reviews, on a sheet of its own.
struct AskCard: View {
    let model: AppModel
    let item: AskItem
    /// Opens the sheet that asks for words. It belongs to the screen: this card may leave the lazy list meanwhile.
    let tryAgain: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            outcome.padding(Theme.Space.l)
            if item.photosMissing { photosMissing }  // above the review, which reaches past the end of the screen
            ForEach(item.questions) { question in
                Hairline()
                QuestionReview(question: question, number: item.questions.count > 1 ? question.index : nil)
            }
            if item.phase == .answered, item.questions.isEmpty {
                note {
                    ProgressView()
                    Text("Writing the review…").foregroundStyle(Theme.soft)
                }
            }
            ForEach(item.issues, id: \.self) { issue in
                if item.phase == .done || item.phase == .answered {
                    note { Label(issue, systemImage: "eye.trianglebadge.exclamationmark").foregroundStyle(Theme.warn) }
                }
            }
        }
        .card()
    }

    /// What there is to say now: the time left, the answer, or why there is none.
    @ViewBuilder private var outcome: some View {
        switch item.phase {
        case .waiting:
            if let place = model.placeInLine(item.id) {
                // One line: the answer people wait for is on a card below this one.
                Label(place, systemImage: "hourglass").font(.subheadline).foregroundStyle(Theme.soft)
            } else {
                CountdownView(startedAt: item.startedAt, deadline: item.deadline)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                if !item.answers.isEmpty { answer }  // it came, then the connection broke or the review was cut
                Label {
                    Text(message).foregroundStyle(Theme.ink)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.margin)
                }
                if !item.jpegs.isEmpty {
                    Button("Try again", action: tryAgain).buttonStyle(SheetButtonStyle())
                }
            }
        case .answered, .done:
            answer
        }
    }

    /// The answer as large as it fits, then the clock.
    private var answer: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(item.answers.map(\.answer).joined(separator: " · "))
                .font(.system(size: 64, weight: .heavy, design: .rounded))
                .minimumScaleFactor(0.35).lineLimit(2)
                .foregroundStyle(Theme.ink)
                .accessibilityLabel(Self.spoken(item))
                .padding(.top, -Theme.Space.s)  // letters this large bring air of their own
            // The bar beside the time, or under it when large text leaves it no room.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.m) { clock }
                VStack(alignment: .leading, spacing: Theme.Space.s) { clock }
            }
            if let clientMs = item.clientMs, let ttfaMs = item.ttfaMs {
                Text(Self.timing(clientMs: clientMs, ttfaMs: ttfaMs, model: item.model))
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.soft)
            }
        }
    }

    /// When the answer came, against the time limit, in numbers and as a bar.
    @ViewBuilder private var clock: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            if let clientMs = item.clientMs {
                Text(Shown.seconds(ms: Double(clientMs))).font(.title2.monospacedDigit().bold())
            }
            Text(item.late ? "late" : "of \(item.deadline) s")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(item.late ? Theme.margin : Theme.soft)
        }
        .foregroundStyle(item.late ? Theme.margin : Theme.ink)
        .fixedSize()  // never broken over two lines: the bar moves instead
        if let clientMs = item.clientMs {
            DeadlineBar(usedMs: clientMs, limitS: Double(item.deadline), isLate: item.late).frame(minWidth: 72)
        }
    }

    /// Under an answer whose photos the relay could not store: send them again, or leave it at that.
    private var photosMissing: some View {
        note {
            if item.isResending {
                ProgressView()
                Text("Sending the photos again…").foregroundStyle(Theme.soft)
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    Label(AskItem.photosMissingText, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warn)
                    SideBySide {
                        Button("Try again") { model.resendPhotos(item.id) }
                        Button("Quit") { model.dropPhotos(item.id) }
                    }
                }
            }
        }
    }

    /// A line of the card, under a hairline of its own.
    ///
    /// - Parameter content: `() -> some View`, laid out in a row.
    /// - Returns: `some View`.
    private func note(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Hairline()
            HStack(spacing: Theme.Space.s) { content() }
                .font(.subheadline)
                .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.m)
        }
    }

    /// Splits the wait for an answer in two: the model, and everything else.
    ///
    /// The relay's time to the answer is almost all model time. The rest is capture, network, screen.
    ///
    /// - Parameters:
    ///   - clientMs: `Int`, milliseconds from the tap to the answer, on this phone.
    ///   - ttfaMs: `Int`, milliseconds from the request to the answer, on the relay.
    ///   - model: `String?`, the one that answered, when the relay named it.
    /// - Returns: `String`, the small line under the clock.
    static func timing(clientMs: Int, ttfaMs: Int, model: String?) -> String {
        var line = "Model \(precise(ttfaMs)) · everything else \(precise(max(0, clientMs - max(0, ttfaMs))))"
        if let model { line += " · \(model)" }
        return line
    }

    /// Writes the answer as VoiceOver reads it, on the card and when it lands.
    ///
    /// - Parameter item: `AskItem`.
    /// - Returns: `String`, the answers of all its questions.
    static func spoken(_ item: AskItem) -> String {
        "Answer: " + item.answers.map(\.answer).joined(separator: ", ")
    }

    /// Writes a duration, in milliseconds below one second, so a small overhead stays visible.
    ///
    /// - Parameter ms: `Int`.
    /// - Returns: `String`, "180 ms" or "3.2 s".
    static func precise(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : Shown.seconds(ms: Double(ms))
    }
}
