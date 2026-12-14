//  Additions+Look.swift — a colour with a light and a dark value (Views/Shared/Theme.swift).

// doc: https://developer.apple.com/documentation/uikit/uiuserinterfacestyle — iOS 12.0
public enum UIUserInterfaceStyle: Int, Sendable { case unspecified, light, dark }

// doc: https://developer.apple.com/documentation/uikit/uitraitcollection — iOS 8.0. Only what a colour asks.
open class UITraitCollection: NSObject, @unchecked Sendable {
    // doc: https://developer.apple.com/documentation/uikit/uitraitcollection/userinterfacestyle — iOS 12.0
    open var userInterfaceStyle: UIUserInterfaceStyle { fatalError() }
}

extension UIColor {
    // doc: https://developer.apple.com/documentation/uikit/uicolor/init(dynamicprovider:) — iOS 13.0
    public convenience init(dynamicProvider: @escaping (UITraitCollection) -> UIColor) { self.init(white: 0, alpha: 1) }
}
