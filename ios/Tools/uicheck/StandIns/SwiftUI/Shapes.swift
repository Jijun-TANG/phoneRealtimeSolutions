//  Shapes.swift — shape styles (colours, materials, gradients), shapes, animation.

// MARK: ShapeStyle

// from memory. `.foregroundStyle(.red)`, `.secondary`, `.tint`, `.regularMaterial` resolve through the
// constrained extensions below, as in the SDK. There is no `.accentColor` shape style: write `.tint`
// or `Color.accentColor`.
public protocol ShapeStyle: Sendable {}

// The View conformance is in an extension, as in the SDK: `Color.red` is not main-actor isolated.
extension Color: _Leaf {}
public struct Color: ShapeStyle, Hashable {
    // doc: https://developer.apple.com/documentation/swiftui/color/init(uicolor:) — iOS 15.0
    // `Color(_ color: UIColor)` (as in `Color(.systemBackground)`) is NOT declared: the documentation marks
    // it deprecated (https://developer.apple.com/documentation/swiftui/color/init(_:)-5dwxf).
    nonisolated public init(uiColor: UIColor) {}
    nonisolated public init(cgColor: CGColor) {}
    nonisolated public init(_ name: String, bundle: Bundle? = nil) {}
    nonisolated public init(_ colorSpace: Color.RGBColorSpace = .sRGB, red: Double, green: Double, blue: Double, opacity: Double = 1) {}
    nonisolated public init(_ colorSpace: Color.RGBColorSpace = .sRGB, white: Double, opacity: Double = 1) {}
    nonisolated public init(hue: Double, saturation: Double, brightness: Double, opacity: Double = 1) {}
    public enum RGBColorSpace: Hashable, Sendable { case sRGB, sRGBLinear, displayP3 }
    nonisolated public func opacity(_ opacity: Double) -> Color { self }

    public static var red: Color { fatalError() }
    public static var orange: Color { fatalError() }
    public static var yellow: Color { fatalError() }
    public static var green: Color { fatalError() }
    public static var mint: Color { fatalError() }
    public static var teal: Color { fatalError() }
    public static var cyan: Color { fatalError() }
    public static var blue: Color { fatalError() }
    public static var indigo: Color { fatalError() }
    public static var purple: Color { fatalError() }
    public static var pink: Color { fatalError() }
    public static var brown: Color { fatalError() }
    public static var white: Color { fatalError() }
    public static var gray: Color { fatalError() }
    public static var black: Color { fatalError() }
    public static var clear: Color { fatalError() }
    public static var primary: Color { fatalError() }
    public static var secondary: Color { fatalError() }
    public static var accentColor: Color { fatalError() }
}
extension ShapeStyle where Self == Color {
    public static var red: Color { fatalError() }
    public static var orange: Color { fatalError() }
    public static var yellow: Color { fatalError() }
    public static var green: Color { fatalError() }
    public static var mint: Color { fatalError() }
    public static var teal: Color { fatalError() }
    public static var cyan: Color { fatalError() }
    public static var blue: Color { fatalError() }
    public static var indigo: Color { fatalError() }
    public static var purple: Color { fatalError() }
    public static var pink: Color { fatalError() }
    public static var brown: Color { fatalError() }
    public static var white: Color { fatalError() }
    public static var gray: Color { fatalError() }
    public static var black: Color { fatalError() }
    public static var clear: Color { fatalError() }
}

public struct HierarchicalShapeStyle: ShapeStyle {}
extension ShapeStyle where Self == HierarchicalShapeStyle {
    public static var primary: HierarchicalShapeStyle { fatalError() }
    public static var secondary: HierarchicalShapeStyle { fatalError() }
    public static var tertiary: HierarchicalShapeStyle { fatalError() }
    public static var quaternary: HierarchicalShapeStyle { fatalError() }
}
public struct TintShapeStyle: ShapeStyle {}
extension ShapeStyle where Self == TintShapeStyle {
    public static var tint: TintShapeStyle { fatalError() }
}
public struct ForegroundStyle: ShapeStyle {}
extension ShapeStyle where Self == ForegroundStyle {
    public static var foreground: ForegroundStyle { fatalError() }
}
public struct BackgroundStyle: ShapeStyle {}
extension ShapeStyle where Self == BackgroundStyle {
    public static var background: BackgroundStyle { fatalError() }
}
public struct SeparatorShapeStyle: ShapeStyle {}
extension ShapeStyle where Self == SeparatorShapeStyle {
    public static var separator: SeparatorShapeStyle { fatalError() }
}
public struct FillShapeStyle: ShapeStyle {}
extension ShapeStyle where Self == FillShapeStyle {
    public static var fill: FillShapeStyle { fatalError() }
}
public struct Material: ShapeStyle {
    public static var ultraThin: Material { fatalError() }
    public static var thin: Material { fatalError() }
    public static var regular: Material { fatalError() }
    public static var thick: Material { fatalError() }
    public static var ultraThick: Material { fatalError() }
    public static var bar: Material { fatalError() }
}
extension ShapeStyle where Self == Material {
    public static var ultraThinMaterial: Material { fatalError() }
    public static var thinMaterial: Material { fatalError() }
    public static var regularMaterial: Material { fatalError() }
    public static var thickMaterial: Material { fatalError() }
    public static var ultraThickMaterial: Material { fatalError() }
    public static var bar: Material { fatalError() }
}
public struct AnyShapeStyle: ShapeStyle {
    public init<S: ShapeStyle>(_ style: S) {}
}
extension ShapeStyle {
    public func opacity(_ opacity: Double) -> some ShapeStyle { self }
}
public struct Gradient: ShapeStyle, Hashable {
    public init(colors: [Color]) {}
}
extension LinearGradient: _Leaf {}
public struct LinearGradient: ShapeStyle {
    nonisolated public init(colors: [Color], startPoint: UnitPoint, endPoint: UnitPoint) {}
    nonisolated public init(gradient: Gradient, startPoint: UnitPoint, endPoint: UnitPoint) {}
}

// MARK: Shapes

// from memory
public protocol Shape: Sendable, View {}
public protocol InsettableShape: Shape {}
public struct FillStyle: Equatable, Sendable {
    public init(eoFill: Bool = false, antialiased: Bool = true) {}
}
public struct StrokeStyle: Equatable, Sendable {
    public init(lineWidth: CGFloat = 1, lineCap: CGLineCap = .butt, lineJoin: CGLineJoin = .miter, miterLimit: CGFloat = 10,
                dash: [CGFloat] = [CGFloat](), dashPhase: CGFloat = 0) {}
}
public enum CGLineCap: Int32, Sendable { case butt, round, square }
public enum CGLineJoin: Int32, Sendable { case miter, round, bevel }
public enum RoundedCornerStyle: Hashable, Sendable { case circular, continuous }

public struct Rectangle: InsettableShape, _Leaf { nonisolated public init() {} }
public struct Circle: InsettableShape, _Leaf { nonisolated public init() {} }
public struct Ellipse: InsettableShape, _Leaf { nonisolated public init() {} }
public struct Capsule: InsettableShape, _Leaf {
    nonisolated public init(style: RoundedCornerStyle = .continuous) {}
}
public struct RoundedRectangle: InsettableShape, _Leaf {
    // doc: https://developer.apple.com/documentation/swiftui/roundedrectangle/init(cornerradius:style:) — iOS 13.0
    nonisolated public init(cornerRadius: CGFloat, style: RoundedCornerStyle = .continuous) {}
    nonisolated public init(cornerSize: CGSize, style: RoundedCornerStyle = .continuous) {}
}
public struct _StandInShape: InsettableShape, _Leaf {}
extension Shape where Self == Rectangle { public static var rect: Rectangle { fatalError() } }
extension Shape where Self == Circle { public static var circle: Circle { fatalError() } }
extension Shape where Self == Capsule { public static var capsule: Capsule { fatalError() } }
extension Shape where Self == RoundedRectangle {
    public static func rect(cornerRadius: CGFloat, style: RoundedCornerStyle = .continuous) -> RoundedRectangle { fatalError() }
}

extension Shape {
    // doc: https://developer.apple.com/documentation/swiftui/shape/fill(_:style:) — iOS 17.0 (and the iOS 13 form)
    nonisolated public func fill<S: ShapeStyle>(_ content: S, style: FillStyle = FillStyle()) -> some View { self }
    nonisolated public func fill(style: FillStyle = FillStyle()) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/shape/stroke(_:linewidth:antialiased:) — iOS 17.0
    nonisolated public func stroke<S: ShapeStyle>(_ content: S, lineWidth: CGFloat = 1, antialiased: Bool = true) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/shape/stroke(_:style:antialiased:) — iOS 17.0
    nonisolated public func stroke<S: ShapeStyle>(_ content: S, style: StrokeStyle, antialiased: Bool = true) -> some View { self }
    nonisolated public func stroke(lineWidth: CGFloat = 1) -> some Shape { _StandInShape() }
    nonisolated public func stroke(style: StrokeStyle) -> some Shape { _StandInShape() }
    // doc: https://developer.apple.com/documentation/swiftui/shape/trim(from:to:) — iOS 13.0
    nonisolated public func trim(from startFraction: CGFloat = 0, to endFraction: CGFloat = 1) -> some Shape { _StandInShape() }
    nonisolated public func rotation(_ angle: Angle, anchor: UnitPoint = .center) -> some Shape { _StandInShape() }
}
extension InsettableShape {
    nonisolated public func inset(by amount: CGFloat) -> some InsettableShape { _StandInShape() }
    nonisolated public func strokeBorder<S: ShapeStyle>(_ content: S, lineWidth: CGFloat = 1, antialiased: Bool = true) -> some View { self }
}

// MARK: Animation

// from memory
public struct Animation: Equatable, Sendable {
    public static var `default`: Animation { fatalError() }
    public static var linear: Animation { fatalError() }
    public static var easeIn: Animation { fatalError() }
    public static var easeOut: Animation { fatalError() }
    public static var easeInOut: Animation { fatalError() }
    public static var spring: Animation { fatalError() }
    public static var smooth: Animation { fatalError() }
    public static var snappy: Animation { fatalError() }
    public static var bouncy: Animation { fatalError() }
    public static func linear(duration: TimeInterval) -> Animation { fatalError() }
    public static func easeIn(duration: TimeInterval) -> Animation { fatalError() }
    public static func easeOut(duration: TimeInterval) -> Animation { fatalError() }
    public static func easeInOut(duration: TimeInterval) -> Animation { fatalError() }
    public static func spring(duration: TimeInterval = 0.5, bounce: Double = 0.0, blendDuration: Double = 0) -> Animation { fatalError() }
    public func delay(_ delay: TimeInterval) -> Animation { self }
    public func speed(_ speed: Double) -> Animation { self }
    public func repeatCount(_ repeatCount: Int, autoreverses: Bool = true) -> Animation { self }
    public func repeatForever(autoreverses: Bool = true) -> Animation { self }
}
// doc: https://developer.apple.com/documentation/swiftui/withanimation(_:_:) — iOS 13.0
public func withAnimation<Result>(_ animation: Animation? = .default, _ body: () throws -> Result) rethrows -> Result { try body() }

public struct AnyTransition {
    public static var identity: AnyTransition { fatalError() }
    public static var opacity: AnyTransition { fatalError() }
    public static var slide: AnyTransition { fatalError() }
    public static var scale: AnyTransition { fatalError() }
    public static func move(edge: Edge) -> AnyTransition { fatalError() }
    public static func scale(scale: CGFloat, anchor: UnitPoint = .center) -> AnyTransition { fatalError() }
    public static func asymmetric(insertion: AnyTransition, removal: AnyTransition) -> AnyTransition { fatalError() }
    public func combined(with other: AnyTransition) -> AnyTransition { self }
    public func animation(_ animation: Animation?) -> AnyTransition { self }
}
public struct ContentTransition: Equatable, Sendable {
    public static var identity: ContentTransition { fatalError() }
    public static var opacity: ContentTransition { fatalError() }
    public static var interpolate: ContentTransition { fatalError() }
    public static var numericText: ContentTransition { fatalError() }
    public static func numericText(countsDown: Bool = false) -> ContentTransition { fatalError() }
}
