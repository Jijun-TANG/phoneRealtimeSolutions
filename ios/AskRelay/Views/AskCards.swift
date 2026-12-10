//  AskCards.swift — what an ask looks like: the countdown, the big answer, the review of each
//  question. Answer mode and History show the same cards. Moved from the first ScannerView.swift.

import SwiftUI

struct AskCard: View {
    let item: AskItem
    /// Goes straight into `Button(action:)`, which wants a main-actor function.
    let retry: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch item.phase {
            case .waiting:
                CountdownView(startedAt: item.startedAt, deadline: item.deadline)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                if !item.jpegs.isEmpty {
                    Button("Try again", action: retry).buttonStyle(.bordered)
                }
            case .answered, .done:
                answer
            }
            ForEach(item.questions) { QuestionReview(question: $0) }
            if item.phase == .answered {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Writing the review…").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(item.issues, id: \.self) { issue in
                if item.phase == .done || item.phase == .answered {
                    Label(issue, systemImage: "eye.trianglebadge.exclamationmark").font(.subheadline).foregroundStyle(.orange)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.answers.map(\.answer).joined(separator: " · "))
                    .font(.system(size: 56, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.35).lineLimit(2)
                    .accessibilityLabel(Self.spoken(item))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if let clientMs = item.clientMs {
                        Text(Self.seconds(clientMs)).font(.title2.monospacedDigit().bold())
                    }
                    Text(item.late ? "late" : "of \(item.deadline) s")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(item.late ? Color.red : Color.secondary)
                }
            }
            if let clientMs = item.clientMs, let ttfaMs = item.ttfaMs {
                Text(Self.timing(clientMs: clientMs, ttfaMs: ttfaMs, model: item.model))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    /// The relay's time to the answer is almost all model time. The rest is capture, network, screen.
    static func timing(clientMs: Int, ttfaMs: Int, model: String?) -> String {
        var line = "Model \(precise(ttfaMs)) · everything else \(precise(max(0, clientMs - ttfaMs)))"
        if let model { line += " · \(model)" }
        return line
    }

    /// What VoiceOver reads for the answer, and what answer mode announces when it lands.
    static func spoken(_ item: AskItem) -> String {
        "Answer: " + item.answers.map(\.answer).joined(separator: ", ")
    }

    static func seconds(_ ms: Int) -> String {
        String(format: "%.1f s", Double(ms) / 1000)
    }

    /// Milliseconds below one second, so a small overhead stays visible.
    static func precise(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : seconds(ms)
    }
}

struct QuestionReview: View {
    let question: Question

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.questionText).font(.headline)
            if question.kind == "mcq" {
                ForEach(question.choices, id: \.self) { choice in
                    let correct = choice.label == question.answer
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(choice.label).font(.body.bold()).frame(minWidth: 18, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(choice.text).fontWeight(correct ? .semibold : .regular)
                            if !correct, !choice.keyError.isEmpty {  // a wrong choice: just the key error
                                Text(choice.keyError).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if correct {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Correct")
                        }
                    }
                }
            } else if !question.answerText.isEmpty {
                Label(question.answerText, systemImage: "pencil.line").font(.body.weight(.semibold))
            }
            if !question.explanation.isEmpty {
                Text(question.explanation).font(.subheadline).foregroundStyle(.secondary)
            }
            if question.confidence < 0.6 {
                Label("Low confidence: check this", systemImage: "questionmark.circle.fill")
                    .font(.subheadline).foregroundStyle(.orange)
            }
        }
        .padding(.top, 4)
    }
}

struct CountdownView: View {
    let startedAt: Date
    let deadline: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // With Reduce Motion the number stays and the ring stops sweeping: four updates a second are enough for a number.
        TimelineView(.animation(minimumInterval: reduceMotion ? 0.25 : 1.0 / 30)) { context in
            ring(left: max(0, Double(deadline) - context.date.timeIntervalSince(startedAt)))
        }
    }

    private func ring(left: Double) -> some View {
        let seconds = Int(left.rounded(.up))
        // Typed here, so that the chain below has nothing to infer.
        let fraction: CGFloat = reduceMotion ? 1 : CGFloat(left / Double(max(1, deadline)))
        return HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color(uiColor: .tertiarySystemFill), lineWidth: 7)
                Circle().trim(from: 0, to: fraction)
                    .stroke(left > 0 ? Color.accentColor : Color.red, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(seconds)")
                    .font(.title2.monospacedDigit().bold())
            }
            .frame(width: 64, height: 64)
            Text(left > 0 ? "Thinking…" : "Time's up. Still waiting for the answer.")
                .font(.headline).foregroundStyle(left > 0 ? Color.primary : Color.red)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(left > 0 ? "Thinking" : "Time's up. Still waiting for the answer.")
        .accessibilityValue(Text("\(seconds) seconds left"))
    }
}

/// The scene the simulator "photographs": a QCM question, the kind the app is built for.
struct DemoQuestionView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Question 7").font(.caption.weight(.semibold)).foregroundStyle(.gray)
            Text("Quelle est la capitale de l'Australie ?").font(.title3.weight(.semibold))
            ForEach(["A.  Sydney", "B.  Canberra", "C.  Melbourne", "D.  Perth"], id: \.self) {
                Text($0).font(.body)
            }
        }
        .foregroundStyle(.black)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(Color.white)
    }
}
