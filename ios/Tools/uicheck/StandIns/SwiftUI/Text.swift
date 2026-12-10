//  Text.swift — text, localized string keys, fonts, images, labels.

// MARK: LocalizedStringKey

// from memory. A string literal passed to `Text`, `Button`, `Label`… is a LocalizedStringKey, and its
// interpolations accept only the types below (as in the SDK): `Text("\(count) pages")` is a localised key
// for a number or a String. `Text("\(someStruct)")` still compiles, here and in Xcode: the literal then
// becomes a plain String and selects `Text.init<S: StringProtocol>`, which is not localised.
public struct LocalizedStringKey: ExpressibleByStringInterpolation, Equatable, Sendable {
    public init(_ value: String) {}
    public init(stringLiteral value: String) {}
    public init(stringInterpolation: StringInterpolation) {}

    // doc: https://developer.apple.com/documentation/swiftui/localizedstringkey/stringinterpolation — iOS 13.0
    public struct StringInterpolation: StringInterpolationProtocol {
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) {}
        public mutating func appendInterpolation(_ string: String) {}
        public mutating func appendInterpolation(_ substring: Substring) {}
        public mutating func appendInterpolation<T: _FormatSpecifiable>(_ value: T) {}
        public mutating func appendInterpolation<T: _FormatSpecifiable>(_ value: T, specifier: String) {}
        public mutating func appendInterpolation(_ text: Text) {}
        public mutating func appendInterpolation(_ image: Image) {}
        public mutating func appendInterpolation(_ attributedString: AttributedString) {}
        public mutating func appendInterpolation(_ date: Date, style: Text.DateStyle) {}
        public mutating func appendInterpolation<F: FormatStyle>(_ input: F.FormatInput, format: F) where F.FormatInput: Equatable, F.FormatOutput == String {}
    }
}
public protocol _FormatSpecifiable: Equatable {}
extension Int: _FormatSpecifiable {}
extension Int8: _FormatSpecifiable {}
extension Int16: _FormatSpecifiable {}
extension Int32: _FormatSpecifiable {}
extension Int64: _FormatSpecifiable {}
extension UInt: _FormatSpecifiable {}
extension UInt8: _FormatSpecifiable {}
extension UInt16: _FormatSpecifiable {}
extension UInt32: _FormatSpecifiable {}
extension UInt64: _FormatSpecifiable {}
extension Float: _FormatSpecifiable {}
extension Double: _FormatSpecifiable {}
extension CGFloat: _FormatSpecifiable {}

// MARK: Text

// from memory unless a line says otherwise. Modifiers declared on `Text` return `Text` (as in the SDK),
// so they can be used inside an interpolation: `Text("Page \(Text("2").bold()) of 4")`.
// `Text + Text` is not declared: deprecated since iOS 26.0
// (https://developer.apple.com/documentation/swiftui/text/+(_:_:)). Interpolate instead.
extension Text: _Leaf {}
public struct Text: Equatable, Sendable {
    nonisolated public init(_ key: LocalizedStringKey, tableName: String? = nil, bundle: Bundle? = nil, comment: StaticString? = nil) {}
    nonisolated public init<S: StringProtocol>(_ content: S) {}
    nonisolated public init(verbatim content: String) {}
    nonisolated public init(_ attributedContent: AttributedString) {}
    nonisolated public init(_ image: Image) {}
    // doc: https://developer.apple.com/documentation/swiftui/text/init(_:style:) — iOS 14.0
    nonisolated public init(_ date: Date, style: Text.DateStyle) {}
    // doc: https://developer.apple.com/documentation/swiftui/text/init(_:format:) — iOS 15.0 (the String form)
    nonisolated public init<F: FormatStyle>(_ input: F.FormatInput, format: F) where F.FormatInput: Equatable, F.FormatOutput == String {}

    public struct DateStyle: Sendable {
        public static var time: DateStyle { fatalError() }
        public static var date: DateStyle { fatalError() }
        public static var relative: DateStyle { fatalError() }
        public static var offset: DateStyle { fatalError() }
        public static var timer: DateStyle { fatalError() }
    }
    public enum Case: Sendable { case uppercase, lowercase }
    public enum TruncationMode: Sendable { case head, tail, middle }

    nonisolated public func font(_ font: Font?) -> Text { self }
    nonisolated public func fontWeight(_ weight: Font.Weight?) -> Text { self }
    nonisolated public func fontDesign(_ design: Font.Design?) -> Text { self }
    nonisolated public func bold() -> Text { self }
    nonisolated public func bold(_ isActive: Bool) -> Text { self }
    nonisolated public func italic() -> Text { self }
    nonisolated public func italic(_ isActive: Bool) -> Text { self }
    nonisolated public func monospaced(_ isActive: Bool = true) -> Text { self }
    nonisolated public func monospacedDigit() -> Text { self }
    nonisolated public func strikethrough(_ isActive: Bool = true, color: Color? = nil) -> Text { self }
    nonisolated public func underline(_ isActive: Bool = true, color: Color? = nil) -> Text { self }
    nonisolated public func kerning(_ kerning: CGFloat) -> Text { self }
    nonisolated public func tracking(_ tracking: CGFloat) -> Text { self }
    nonisolated public func baselineOffset(_ baselineOffset: CGFloat) -> Text { self }
    // doc: https://developer.apple.com/documentation/swiftui/text/foregroundstyle(_:) — iOS 17.0
    nonisolated public func foregroundStyle<S: ShapeStyle>(_ style: S) -> Text { self }
}

public enum TextAlignment: Hashable, CaseIterable, Sendable { case leading, center, trailing }

// MARK: Font

// from memory; `system(size:weight:design:)` in its iOS 16 form
// doc: https://developer.apple.com/documentation/swiftui/font/system(size:weight:design:) — iOS 16.0
public struct Font: Hashable, Sendable {
    public static var largeTitle: Font { fatalError() }
    public static var title: Font { fatalError() }
    public static var title2: Font { fatalError() }
    public static var title3: Font { fatalError() }
    public static var headline: Font { fatalError() }
    public static var subheadline: Font { fatalError() }
    public static var body: Font { fatalError() }
    public static var callout: Font { fatalError() }
    public static var footnote: Font { fatalError() }
    public static var caption: Font { fatalError() }
    public static var caption2: Font { fatalError() }
    public static func system(size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil) -> Font { fatalError() }
    public static func system(_ style: Font.TextStyle, design: Font.Design? = nil, weight: Font.Weight? = nil) -> Font { fatalError() }
    public func bold() -> Font { self }
    public func italic() -> Font { self }
    public func monospaced() -> Font { self }
    public func monospacedDigit() -> Font { self }
    public func smallCaps() -> Font { self }
    public func weight(_ weight: Font.Weight) -> Font { self }
    public func leading(_ leading: Font.Leading) -> Font { self }

    public struct Weight: Hashable, Sendable {
        public static var ultraLight: Weight { fatalError() }
        public static var thin: Weight { fatalError() }
        public static var light: Weight { fatalError() }
        public static var regular: Weight { fatalError() }
        public static var medium: Weight { fatalError() }
        public static var semibold: Weight { fatalError() }
        public static var bold: Weight { fatalError() }
        public static var heavy: Weight { fatalError() }
        public static var black: Weight { fatalError() }
    }
    public enum Design: Hashable, Sendable { case `default`, serif, rounded, monospaced }
    public enum Leading: Hashable, Sendable { case standard, tight, loose }
    public enum TextStyle: Hashable, CaseIterable, Sendable {
        case largeTitle, title, title2, title3, headline, subheadline, body, callout, footnote, caption, caption2
    }
}

// MARK: Image

// doc: https://developer.apple.com/documentation/swiftui/image/init(systemname:) — iOS 13.0, init(uiimage:) — iOS 13.0
extension Image: _Leaf {}
public struct Image: Equatable, Sendable {
    nonisolated public init(systemName: String) {}
    nonisolated public init(_ name: String, bundle: Bundle? = nil) {}
    nonisolated public init(decorative name: String, bundle: Bundle? = nil) {}
    nonisolated public init(uiImage: UIImage) {}
    // doc: https://developer.apple.com/documentation/swiftui/image/resizable(capinsets:resizingmode:) — iOS 13.0
    nonisolated public func resizable(capInsets: EdgeInsets = EdgeInsets(), resizingMode: Image.ResizingMode = .stretch) -> Image { self }
    // doc: https://developer.apple.com/documentation/swiftui/image/interpolation(_:) — iOS 13.0
    nonisolated public func interpolation(_ interpolation: Image.Interpolation) -> Image { self }
    nonisolated public func renderingMode(_ renderingMode: Image.TemplateRenderingMode?) -> Image { self }
    nonisolated public func symbolRenderingMode(_ mode: SymbolRenderingMode?) -> Image { self }
    nonisolated public func antialiased(_ isAntialiased: Bool) -> Image { self }

    public enum ResizingMode: Hashable, Sendable { case tile, stretch }
    public enum Interpolation: Hashable, Sendable { case none, low, medium, high }
    public enum TemplateRenderingMode: Hashable, Sendable { case template, original }
    public enum Scale: Hashable, Sendable { case small, medium, large }
}
public struct SymbolRenderingMode: Sendable {
    public static var monochrome: SymbolRenderingMode { fatalError() }
    public static var multicolor: SymbolRenderingMode { fatalError() }
    public static var hierarchical: SymbolRenderingMode { fatalError() }
    public static var palette: SymbolRenderingMode { fatalError() }
}
public struct SymbolVariants: Hashable, Sendable {
    public static var none: SymbolVariants { fatalError() }
    public static var fill: SymbolVariants { fatalError() }
    public static var circle: SymbolVariants { fatalError() }
    public static var slash: SymbolVariants { fatalError() }
    public var fill: SymbolVariants { fatalError() }
    public var circle: SymbolVariants { fatalError() }
}

// MARK: Label

// from memory (iOS 14)
public struct Label<Title: View, Icon: View>: _Leaf {
    nonisolated public init(@ViewBuilder title: () -> Title, @ViewBuilder icon: () -> Icon) {}
}
extension Label where Title == Text, Icon == Image {
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage name: String) {}
    nonisolated public init<S: StringProtocol>(_ title: S, systemImage name: String) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, image name: String) {}
    nonisolated public init<S: StringProtocol>(_ title: S, image name: String) {}
}
