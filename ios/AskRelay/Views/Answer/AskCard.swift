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
    ///
    /// `body` draws it at the top of the card, and SwiftUI draws it again each time `AskItem.apply` has taken in an
    /// event of the relay. It starts as the place in line or as `CountdownView`, and becomes the part `answer` when the
    /// relay's `answer` event is there, or a reason when the ask has failed. "Try again" only opens a sheet: `tryAgain`
    /// is a function that `AnswerView` has handed over, and `AppModel.retry` runs after Send in that sheet. When the
    /// vision model has refused to answer, the button is missing, because `AskItem.apply` has dropped the photos.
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
    ///
    /// `outcome` shows it from the relay's `answer` event on, while the review is still being written below. It stays
    /// on the card, above the reason, when the connection breaks after that. The small grey line comes from `timing`,
    /// once the time of the phone and that of the relay are both known.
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
    ///
    /// `answer` gives it to SwiftUI in two arrangements, as a row and as a column, and the first that fits the width is
    /// used. The time is the phone's own, from the start of the countdown to the answer. Whether it was late has been
    /// decided before, in `AskItem.apply`: by the relay's word, or by the phone's clock when the way back took too
    /// long. `DeadlineBar` takes its colour from the same decision.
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
    ///
    /// `body` shows it between the answer and the review, at the earliest after the relay's last event, `done`. "Try
    /// again" calls `AppModel.resendPhotos`: the same ask goes out once more, beside whatever else is asked meanwhile,
    /// and the relay stores the photos without asking the vision model a second time. While that runs, a spinner takes
    /// the place of the buttons. Once the photos are stored, or after "Quit", which calls `AppModel.dropPhotos`, this
    /// part leaves the card. If the photo store fails again, the buttons come back.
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
    /// `photosMissing` stands in it, and so do the lines that `body` writes below the answer: "Writing the review…",
    /// and what the vision model had to say about the photo, such as that it is blurred. It is only a frame for what it
    /// is given. `AskItem.note` has the same name and is something else: words that go to the vision model with the
    /// question.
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
    /// `answer` calls it when both times are there: the phone's, which `AskItem.apply` has taken, and the relay's,
    /// which came with the `answer` event. `precise` writes each of them. When an answer feels slow, this is the line
    /// to look at: it shows apart what the vision model took, and what the phone and the network took.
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
    /// The large letters in `answer` carry it as their label, and `AnswerView.announceAnswer` has the same sentence
    /// spoken when the answer arrives. VoiceOver is the screen reader of iOS. The card separates several answers by
    /// dots, this text by commas, as one would say them.
    ///
    /// - Parameter item: `AskItem`.
    /// - Returns: `String`, the answers of all its questions.
    static func spoken(_ item: AskItem) -> String {
        "Answer: " + item.answers.map(\.answer).joined(separator: ", ")
    }

    /// Writes a duration, in milliseconds below one second, so a small overhead stays visible.
    ///
    /// `timing` calls it twice, for the part of the vision model and for the rest. From one second on, `Shown.seconds`
    /// does the writing, as for the large time in `clock`.
    ///
    /// - Parameter ms: `Int`.
    /// - Returns: `String`, "180 ms" or "3.2 s".
    static func precise(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : Shown.seconds(ms: Double(ms))
    }
}
