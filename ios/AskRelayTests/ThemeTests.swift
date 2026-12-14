//  ThemeTests.swift — the look keeps what it promises: every colour of words can be read, light and dark, and the
//  deadline bar shows the part of the limit that was used. Xcode only (UIKit colours, a SwiftUI view).

import SwiftUI
import Testing
import UIKit

@testable import AskRelay

/// `Theme` and `DeadlineBar`, checked by numbers: no screen is drawn.
struct ThemeTests {
    /// Every colour of words reaches the 4.5 to 1 that WCAG AA asks for text.
    ///
    /// On our sheets, on the page, on a row of a system form, on a filled button.
    ///
    /// - Parameter style: `UIUserInterfaceStyle`, light or dark.
    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func everyColourOfWordsCanBeRead(style: UIUserInterfaceStyle) {
        let words = [
            "ink": Theme.ink, "soft": Theme.soft, "pen": Theme.pen, "margin": Theme.margin, "right": Theme.right,
            "warn": Theme.warn,
        ]
        let surfaces = [
            "sheet": UIColor(Theme.sheet), "paper": UIColor(Theme.paper), "row": .secondarySystemGroupedBackground,
        ]
        for (word, color) in words {
            for (surface, background) in surfaces {
                #expect(Self.contrast(UIColor(color), background, style) >= 4.5, "\(word) on \(surface)")
            }
        }
        #expect(Self.contrast(UIColor(Theme.onPen), UIColor(Theme.pen), style) >= 4.5)
        // The welcome screen writes on the page of the form itself.
        #expect(Self.contrast(UIColor(Theme.soft), .systemGroupedBackground, style) >= 4.5)
    }

    /// The bar fills with the part of the limit that was used, never past its end. A limit of 0 fills it.
    ///
    /// Late fills it whatever the number says: on an answer card the number is the phone's, and late on the relay's
    /// clock is late too.
    @MainActor @Test func theBarShowsThePartOfTheLimitThatWasUsed() {
        #expect(DeadlineBar(usedMs: 2500, limitS: 10, isLate: false).share == 0.25)
        #expect(DeadlineBar(usedMs: 10_400, limitS: 10, isLate: false).share == 1)
        #expect(DeadlineBar(usedMs: 9_900, limitS: 10, isLate: true).share == 1)  // late on the relay's clock
        #expect(DeadlineBar(usedMs: 1, limitS: 0, isLate: false).share == 1)
    }

    /// The contrast ratio of WCAG 2, 1 to 21.
    ///
    /// - Parameters:
    ///   - one: `UIColor`.
    ///   - other: `UIColor`.
    ///   - style: `UIUserInterfaceStyle`, the appearance both are drawn in.
    /// - Returns: `CGFloat`.
    private static func contrast(_ one: UIColor, _ other: UIColor, _ style: UIUserInterfaceStyle) -> CGFloat {
        let (a, b) = (luminance(one, style), luminance(other, style))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The relative luminance of WCAG 2, 0 (black) to 1 (white).
    ///
    /// - Parameters:
    ///   - color: `UIColor`.
    ///   - style: `UIUserInterfaceStyle`, the appearance it is drawn in.
    /// - Returns: `CGFloat`.
    private static func luminance(_ color: UIColor, _ style: UIUserInterfaceStyle) -> CGFloat {
        var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        color.resolvedColor(with: .init(userInterfaceStyle: style)).getRed(&red, green: &green, blue: &blue, alpha: nil)
        let parts = [red, green, blue].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    }
}
