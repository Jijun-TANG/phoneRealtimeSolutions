//  Core.swift — View, the view builder, the app and its scene.
//  Stand-in declarations: signatures as documented, bodies never run. Read ../../README.md first.
//  The documentation now writes `@ContentBuilder` where the iOS 18 SDK says `@ViewBuilder`: same builder.

@_exported import AppleFoundation
@_exported import Observation
@_exported import UIKit  // on iOS `import SwiftUI` makes UIKit visible (UIApplication, UIImage, UIColor)

// MARK: View

// doc: https://developer.apple.com/documentation/swiftui/view — iOS 13.0 (`@MainActor @preconcurrency protocol View`)
@MainActor @preconcurrency public protocol View {
    associatedtype Body: View
    @ViewBuilder @MainActor @preconcurrency var body: Self.Body { get }
}
extension Never: View {
    public var body: Never { fatalError() }
}
/// A stand-in view with no body of its own.
@MainActor @preconcurrency public protocol _Leaf: View where Body == Never {}
extension _Leaf {
    public var body: Never { fatalError() }
}

// from memory
public struct EmptyView: _Leaf, Sendable { nonisolated public init() {} }
public struct AnyView: _Leaf {
    nonisolated public init<V: View>(_ view: V) {}
    nonisolated public init<V: View>(erasing view: V) {}
}
public struct TupleView<T>: _Leaf {}
public struct _ConditionalContent<TrueContent, FalseContent> {}
extension _ConditionalContent: View where TrueContent: View, FalseContent: View {
    public var body: Never { fatalError() }
}
extension Optional: View where Wrapped: View {
    public var body: Never { fatalError() }
}

// from memory; `buildBlock` over a parameter pack as in the iOS 17+ SDK (no limit of ten children)
@resultBuilder public struct ViewBuilder {
    public static func buildExpression<Content: View>(_ content: Content) -> Content { content }
    public static func buildBlock() -> EmptyView { EmptyView() }
    public static func buildBlock<Content: View>(_ content: Content) -> Content { content }
    public static func buildBlock<each Content: View>(_ content: repeat each Content) -> TupleView<(repeat each Content)> { fatalError() }
    public static func buildIf<Content: View>(_ content: Content?) -> Content? { content }
    public static func buildEither<TrueContent: View, FalseContent: View>(first: TrueContent) -> _ConditionalContent<TrueContent, FalseContent> { fatalError() }
    public static func buildEither<TrueContent: View, FalseContent: View>(second: FalseContent) -> _ConditionalContent<TrueContent, FalseContent> { fatalError() }
    public static func buildLimitedAvailability<Content: View>(_ content: Content) -> AnyView { fatalError() }
}

// from memory
public struct Group<Content> {}
extension Group: View where Content: View {
    public var body: Never { fatalError() }
    nonisolated public init(@ViewBuilder content: () -> Content) {}
}

// from memory
@MainActor @preconcurrency public protocol ViewModifier {
    associatedtype Body: View
    @ViewBuilder @MainActor @preconcurrency func body(content: Self.Content) -> Self.Body
    typealias Content = _ViewModifier_Content<Self>
}
public struct _ViewModifier_Content<Modifier: ViewModifier>: _Leaf {}
extension View {
    nonisolated public func modifier<T: ViewModifier>(_ modifier: T) -> some View { self }
}

// MARK: App and scene

// doc: https://developer.apple.com/documentation/swiftui/app — iOS 14.0 (`@MainActor @preconcurrency protocol App`)
@MainActor @preconcurrency public protocol App {
    associatedtype Body: Scene
    @SceneBuilder @MainActor @preconcurrency var body: Self.Body { get }
    @MainActor @preconcurrency init()
}
extension App {
    // doc: https://developer.apple.com/documentation/swiftui/app/main() — iOS 14.0
    @MainActor @preconcurrency public static func main() { fatalError() }
}

// doc: https://developer.apple.com/documentation/swiftui/scene — iOS 14.0 (`@MainActor @preconcurrency protocol Scene`)
@MainActor @preconcurrency public protocol Scene {
    associatedtype Body: Scene
    @SceneBuilder @MainActor @preconcurrency var body: Self.Body { get }
}
extension Never: Scene {}
public struct _TupleScene<T>: Scene { public var body: Never { fatalError() } }
@resultBuilder public struct SceneBuilder {
    public static func buildExpression<Content: Scene>(_ content: Content) -> Content { content }
    public static func buildBlock<Content: Scene>(_ content: Content) -> Content { content }
    public static func buildBlock<each Content: Scene>(_ content: repeat each Content) -> _TupleScene<(repeat each Content)> { fatalError() }
}

public struct WindowGroup<Content: View>: Scene {
    public var body: Never { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/windowgroup/init(makecontent:) — iOS 14.0
    // (`WindowGroup { … }` in source; `init(content:)` is deprecated since iOS 18.0)
    nonisolated public init(@ViewBuilder makeContent: @escaping () -> Content) {}
}

extension Scene {
    // doc: https://developer.apple.com/documentation/swiftui/scene/onchange(of:initial:_:) — iOS 17.0
    nonisolated public func onChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping () -> Void) -> some Scene { self }
    nonisolated public func onChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> some Scene { self }
}

// doc: https://developer.apple.com/documentation/swiftui/scenephase — iOS 14.0
public enum ScenePhase: Comparable, Hashable, Sendable {
    case background, inactive, active
}
