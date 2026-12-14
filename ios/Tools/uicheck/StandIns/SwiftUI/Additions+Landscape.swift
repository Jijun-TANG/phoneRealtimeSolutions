//  Additions+Landscape.swift — a stack that is horizontal or vertical (Views/Answer/AnswerView.swift).

// doc: https://developer.apple.com/documentation/swiftui/layout — iOS 16.0. Only what a screen calls.
public protocol Layout {}
extension Layout {
    // doc: https://developer.apple.com/documentation/swiftui/layout/callasfunction(_:) — iOS 16.0
    public func callAsFunction<V: View>(@ViewBuilder _ content: () -> V) -> some View { content() }
}
// doc: https://developer.apple.com/documentation/swiftui/anylayout — iOS 16.0
public struct AnyLayout: Layout, Sendable {
    public init<L: Layout>(_ layout: L) {}
}
// doc: https://developer.apple.com/documentation/swiftui/hstacklayout — iOS 16.0
public struct HStackLayout: Layout, Sendable {
    public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil) {}
}
// doc: https://developer.apple.com/documentation/swiftui/vstacklayout — iOS 16.0
public struct VStackLayout: Layout, Sendable {
    public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil) {}
}
