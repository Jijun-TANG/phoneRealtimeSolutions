//  QuestionReview.swift — one question reviewed, as on a marked exam sheet: its text, its choices with the right one
//  marked, why. Answer mode and History show the same.

import SwiftUI

/// The question as printed, at the right of the red margin line; the teacher's marks at its left. The line runs from
/// top to bottom: place the view with no distance to the edges of its sheet.
struct QuestionReview: View {
    let question: Question
    /// Its number, in the margin: for a photo with more than one question.
    var number: Int?

    /// Wide enough for the largest mark, narrow enough to leave the words their room on a phone.
    private static let marginWidth: CGFloat = 44
    /// The column of the letters A, B, C: it grows with them, so that the choices stay in line.
    @ScaledMetric private var labelWidth: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Text(question.questionText)
                .font(.title3).fontDesign(.serif)
                .overlay(alignment: .leadingFirstTextBaseline) { numberInMargin }
            if question.kind == "mcq" {
                ForEach(question.choices, id: \.self) { choice in
                    row(choice, isCorrect: choice.label == question.answer)
                }
            } else if !question.answerText.isEmpty {
                Text(question.answerText)
                    .font(.system(.title3, design: .rounded, weight: .heavy))
                    .overlay(alignment: .leadingFirstTextBaseline) { mark("pencil.line", Theme.right) }
            }
            if !question.explanation.isEmpty {
                Text(question.explanation).font(.subheadline).foregroundStyle(Theme.soft)
            }
            if question.confidence < 0.6 {
                Text("Low confidence: check this")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.warn)
                    .overlay(alignment: .leadingFirstTextBaseline) { mark("questionmark", Theme.warn) }
            }
        }
        .foregroundStyle(Theme.ink)
        .padding(.leading, Self.marginWidth + Theme.Space.m)
        .padding(.trailing, Theme.Space.l)
        .padding(.vertical, Theme.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .leading) {
            Theme.margin.frame(width: 2).padding(.leading, Self.marginWidth - 2)
        }
    }

    /// One choice as printed: its letter, its text, and under a wrong one what is wrong with it.
    ///
    /// `body` calls it for each choice of a multiple-choice question, in the order the relay sent them. The right one
    /// is bold and gets its green check mark from `mark`. A hit of the search brings no choices, so `SearchHitView`
    /// shows no such row: there the answer is written out below the question.
    ///
    /// - Parameters:
    ///   - choice: `Choice`.
    ///   - isCorrect: `Bool`, whether it is the answer.
    /// - Returns: `some View`.
    private func row(_ choice: Choice, isCorrect: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(choice.label)
                .font(.body.weight(.semibold)).foregroundStyle(isCorrect ? Theme.ink : Theme.soft)
                .frame(minWidth: labelWidth, alignment: .leading)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(choice.text).fontDesign(.serif).fontWeight(isCorrect ? .bold : .regular)
                if !isCorrect, !choice.keyError.isEmpty {
                    Text(choice.keyError).font(.footnote).foregroundStyle(Theme.soft)
                }
            }
        }
        // Without it a row of History cuts the second line off at large text sizes.
        .fixedSize(horizontal: false, vertical: true)
        .overlay(alignment: .leadingFirstTextBaseline) {
            // VoiceOver reads by position: the letter and the text first, then that the choice is correct.
            if isCorrect { mark("checkmark", Theme.right, says: "Correct").accessibilitySortPriority(-1) }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: The margin

    /// The question's number, when it has one to tell it from the others.
    ///
    /// `body` lays it over the first line of the question. The number comes from the view around it: `AskCard` and
    /// `PastAskSection` pass one only when the photo held more than one question, and `SearchHitView` never does.
    @ViewBuilder private var numberInMargin: some View {
        if let number {
            inMargin(Text("\(number)").font(.headline.monospacedDigit()).foregroundStyle(Theme.soft))
                .accessibilityHidden(true)  // read in order, the questions need no number
        }
    }

    /// A teacher's mark beside the line it judges.
    ///
    /// `row` uses it for the check mark of the right choice. `body` uses it for the pencil beside a fill-in answer, and
    /// for the question mark beside the warning that the vision model was not sure of its answer. `inMargin` then moves
    /// the symbol to the left of the red line, which `body` draws behind the whole question.
    ///
    /// - Parameters:
    ///   - symbol: `String`, an SF Symbol.
    ///   - color: `Color`.
    ///   - words: `String?`, what VoiceOver reads, nil when the line itself says it.
    /// - Returns: `some View`.
    private func mark(_ symbol: String, _ color: Color, says words: String? = nil) -> some View {
        inMargin(Image(systemName: symbol).font(.title3.weight(.bold)).foregroundStyle(color))
            .accessibilityLabel(words ?? "")
            .accessibilityHidden(words == nil)
    }

    /// Moves what is drawn over the start of a line into the margin, at the left of the red line.
    ///
    /// `mark` and `numberInMargin` both go through here, so everything in the margin stands at the same distance from
    /// the text. `body` keeps exactly that room free on the left: the two are tied together by `marginWidth`, and one
    /// cannot change without the other.
    ///
    /// - Parameter content: `some View`.
    /// - Returns: `some View`.
    private func inMargin(_ content: some View) -> some View {
        content
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // the margin does not grow with the text
            .frame(width: Self.marginWidth - 2)
            .offset(x: -(Self.marginWidth + Theme.Space.m))
    }
}
