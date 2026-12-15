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
    /// It runs once for the light look and once for the dark one. Each colour of `Theme` that is used for words is
    /// tried on each surface it can stand on, and `contrast` gives the number. The relay's web page has the same
    /// colours under the same names, so a colour that is changed here has to be changed there as well.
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
    ///
    /// Only `DeadlineBar.share` is asked, and no bar is drawn: on the screen the coloured part is stretched by this
    /// number. `AskCard` shows the bar beside the time of an answer, and the history shows one for each old ask that
    /// got an answer. A view belongs to the main actor, and so does this test.
    @MainActor @Test func theBarShowsThePartOfTheLimitThatWasUsed() {
        #expect(DeadlineBar(usedMs: 2500, limitS: 10, isLate: false).share == 0.25)
        #expect(DeadlineBar(usedMs: 10_400, limitS: 10, isLate: false).share == 1)
        #expect(DeadlineBar(usedMs: 9_900, limitS: 10, isLate: true).share == 1)  // late on the relay's clock
        #expect(DeadlineBar(usedMs: 1, limitS: 0, isLate: false).share == 1)
    }

    /// The contrast ratio of WCAG 2, 1 to 21.
    ///
    /// `everyColourOfWordsCanBeRead` calls it for each pair of words and surface. It asks `luminance` for both colours
    /// and puts the brighter one first, so it does not matter in which order they come. The small number added on both
    /// sides is part of the definition, and it keeps black from being a division by zero.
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
    /// `contrast` needs it for each of its two colours. A colour of `Theme` only settles on its value when iOS draws
    /// it, so the first step is to ask for the value in the given look. Then red, green and blue are turned into
    /// amounts of light and added up with weights, in which green counts most.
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
