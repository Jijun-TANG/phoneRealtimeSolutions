//  Theme.swift — the look of the app in one place: colours, radii, spacing.
//
//  The exam sheet. Questions are printed on French school paper: pale blue ruling, one red margin line, and what
//  belongs to the teacher (the number of the question, the mark) stands in the margin. Two things matter on screen:
//  the answer, and whether it came in time. Everything else is quiet.
//
//  Type: the interface in the system sans, the question and its choices in the system serif (as printed), the answer
//  in the rounded heavy face, numbers that change in tabular figures.
//  The relay's web page uses the same names for the same colours: change them in both places.

import SwiftUI
import UIKit

/// The colours, the corners and the distances of the exam sheet. Every screen takes them from here.
enum Theme {
    /// The page of answer mode, and the face of an outlined button: a cool white, blue-black in the dark.
    static let paper = color(light: 0xF4F6FB, dark: 0x10131C)
    /// What lies on the page: cards, the panel of buttons, the notice.
    static let sheet = color(light: 0xFFFFFF, dark: 0x1A1F2C)
    /// Text.
    static let ink = color(light: 0x1A2038, dark: 0xE8EBF5)
    /// Text that comes second.
    static let soft = color(light: 0x5A6280, dark: 0xA1A9C2)
    /// Borders, hairlines, the empty part of a bar.
    static let rule = color(light: 0xD5DBEC, dark: 0x30374B)
    /// The ballpoint: what can be tapped, what is selected.
    static let pen = color(light: 0x2747C7, dark: 0x93A8FF)
    /// Words and symbols on a button filled with `pen`.
    static let onPen = color(light: 0xFFFFFF, dark: 0x10131C)
    /// The margin line of a question sheet, and what went wrong or goes away: failed, late, discard.
    static let margin = color(light: 0xCF3348, dark: 0xFF8291)
    /// Correct, in time.
    static let right = color(light: 0x17784A, dark: 0x55CC90)
    /// To be checked.
    static let warn = color(light: 0x8F5B00, dark: 0xE9B95C)

    /// The corners, by what they belong to.
    enum Radius {
        static let mark: CGFloat = 6
        static let control: CGFloat = 10
        static let sheet: CGFloat = 16
    }

    /// The distances, on a scale of 4 points.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// One colour for both appearances: iOS asks for the right one each time it draws.
    ///
    /// Every colour at the top of `Theme` is made with it, once, when a screen needs that colour for the first time.
    /// The choice between light and dark comes later, so no view has to do anything when the phone changes its
    /// appearance. `ThemeTests` checks that every colour of words can be read in both appearances. The relay's web page
    /// has the same values under the same names, and the two are changed together.
    ///
    /// - Parameters:
    ///   - light: `UInt32`, as written on the web, 0xRRGGBB.
    ///   - dark: `UInt32`, the same for the dark appearance.
    /// - Returns: `Color`.
    private static func color(light: UInt32, dark: UInt32) -> Color {
        let (light, dark) = (uiColor(light), uiColor(dark))
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
    }

    /// Reads a colour as the web writes it.
    ///
    /// `color` calls it twice, for the light and for the dark value. The notation is the one of the web page's style
    /// sheet, so a value can be copied from one file to the other digit by digit.
    ///
    /// - Parameter hex: `UInt32`, 0xRRGGBB.
    /// - Returns: `UIColor`, opaque.
    private static func uiColor(_ hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}
