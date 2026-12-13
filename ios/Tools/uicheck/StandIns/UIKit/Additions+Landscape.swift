//  Additions+Landscape.swift — the window a view is in, and how its scene is held (Platform/Camera.swift).

// doc: https://developer.apple.com/documentation/uikit/uiinterfaceorientation — iOS 2.0
public enum UIInterfaceOrientation: Int, Sendable { case unknown, portrait, portraitUpsideDown, landscapeRight, landscapeLeft }

extension UIView {
    // doc: https://developer.apple.com/documentation/uikit/uiview/window — iOS 2.0
    public var window: UIWindow? { fatalError() }
}
// doc: https://developer.apple.com/documentation/uikit/uiwindow — iOS 2.0 (`@MainActor class UIWindow`)
@MainActor open class UIWindow: UIView {
    // doc: https://developer.apple.com/documentation/uikit/uiwindow/windowscene — iOS 13.0
    open var windowScene: UIWindowScene? { get { fatalError() } set {} }
}
// doc: https://developer.apple.com/documentation/uikit/uiwindowscene — iOS 13.0 (`@MainActor class UIWindowScene : UIScene`)
@MainActor open class UIWindowScene: UIResponder {
    // doc: https://developer.apple.com/documentation/uikit/uiwindowscene/effectivegeometry — iOS 16.0 (key-value observable)
    open var effectiveGeometry: UIWindowScene.Geometry { fatalError() }
    public final class Geometry: NSObject {
        // doc: https://developer.apple.com/documentation/uikit/uiwindowscene/geometry/interfaceorientation — iOS 16.0
        nonisolated public var interfaceOrientation: UIInterfaceOrientation { fatalError() }
    }
}
