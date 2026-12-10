//  Platform.swift — bridges to UIKit: UIViewRepresentable, ImageRenderer.

// doc: https://developer.apple.com/documentation/swiftui/uiviewrepresentable — iOS 13.0
// (`@MainActor @preconcurrency protocol UIViewRepresentable : View where Self.Body == Never`)
@MainActor @preconcurrency public protocol UIViewRepresentable: View where Self.Body == Never {
    associatedtype UIViewType: UIView
    associatedtype Coordinator = Void
    // doc: https://developer.apple.com/documentation/swiftui/uiviewrepresentable/makeuiview(context:) — iOS 13.0
    @MainActor @preconcurrency func makeUIView(context: Self.Context) -> Self.UIViewType
    // doc: https://developer.apple.com/documentation/swiftui/uiviewrepresentable/updateuiview(_:context:) — iOS 13.0
    @MainActor @preconcurrency func updateUIView(_ uiView: Self.UIViewType, context: Self.Context)
    @MainActor @preconcurrency static func dismantleUIView(_ uiView: Self.UIViewType, coordinator: Self.Coordinator)
    @MainActor @preconcurrency func makeCoordinator() -> Self.Coordinator
    typealias Context = UIViewRepresentableContext<Self>
}
extension UIViewRepresentable {
    public var body: Never { fatalError() }
    public static func dismantleUIView(_ uiView: Self.UIViewType, coordinator: Self.Coordinator) {}
}
extension UIViewRepresentable where Coordinator == Void {
    public func makeCoordinator() {}
}
// doc: https://developer.apple.com/documentation/swiftui/uiviewrepresentablecontext — iOS 13.0
@MainActor @preconcurrency public struct UIViewRepresentableContext<Representable: UIViewRepresentable> {
    public var coordinator: Representable.Coordinator { fatalError() }
    public var environment: EnvironmentValues { fatalError() }
}

// doc: https://developer.apple.com/documentation/swiftui/imagerenderer — iOS 16.0
public final class ImageRenderer<Content: View> {
    // doc: https://developer.apple.com/documentation/swiftui/imagerenderer/init(content:) — iOS 16.0
    @MainActor public init(content view: Content) {}
    // doc: https://developer.apple.com/documentation/swiftui/imagerenderer/uiimage — iOS 16.0
    @MainActor public var uiImage: UIImage? { fatalError() }
    @MainActor public var cgImage: CGImage? { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/imagerenderer/scale — iOS 16.0
    @MainActor public var scale: CGFloat { get { fatalError() } set {} }
    @MainActor public var isOpaque: Bool { get { fatalError() } set {} }
}
