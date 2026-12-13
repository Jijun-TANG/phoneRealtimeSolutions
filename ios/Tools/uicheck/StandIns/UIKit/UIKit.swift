//  UIKit.swift — the few UIKit names a SwiftUI app touches: the application, the device, images, colours.
//  Old API (iOS 2–13) is written from memory; the isolation of each class is from its documentation page.
@_exported import AppleFoundation
@_exported import QuartzCore

// MARK: Application and device

// from memory (iOS 2); main-actor like its subclasses UIView and UIApplication
@MainActor open class UIResponder: NSObject {
    nonisolated public override init() {}
}

// doc: https://developer.apple.com/documentation/uikit/uiapplication — iOS 2.0 (`@MainActor class UIApplication`)
@MainActor open class UIApplication: UIResponder {
    public class var shared: UIApplication { fatalError() }
    // doc: https://developer.apple.com/documentation/uikit/uiapplication/isidletimerdisabled — iOS 2.0
    public var isIdleTimerDisabled: Bool { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/uikit/uiapplication/opensettingsurlstring — iOS 8.0 (`nonisolated class let`)
    nonisolated public static let openSettingsURLString: String = ""
    public var applicationState: UIApplication.State { fatalError() }
    public enum State: Int, Sendable { case active, inactive, background }
    public struct OpenExternalURLOptionsKey: Hashable, Sendable { public init(rawValue: String) {} }
    // doc: https://developer.apple.com/documentation/uikit/uiapplication/open(_:options:completionhandler:) — iOS 10.0
    public func open(_ url: URL, options: [UIApplication.OpenExternalURLOptionsKey: Any] = [:],
                     completionHandler completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {}
    @discardableResult public func open(_ url: URL, options: [UIApplication.OpenExternalURLOptionsKey: Any] = [:]) async -> Bool { fatalError() }
    public func canOpenURL(_ url: URL) -> Bool { fatalError() }
}

// doc: https://developer.apple.com/documentation/uikit/uidevice — iOS 2.0 (`@MainActor class UIDevice`)
@MainActor open class UIDevice: NSObject {
    public class var current: UIDevice { fatalError() }
    public var name: String { fatalError() }
    public var model: String { fatalError() }
    public var localizedModel: String { fatalError() }
    public var systemName: String { fatalError() }
    public var systemVersion: String { fatalError() }
    public var userInterfaceIdiom: UIUserInterfaceIdiom { fatalError() }
    public var identifierForVendor: UUID? { fatalError() }
}
public enum UIUserInterfaceIdiom: Int, Sendable { case unspecified = -1, phone, pad, tv, carPlay, mac = 5, vision }

// MARK: Views (for UIViewRepresentable)

// doc: https://developer.apple.com/documentation/uikit/uiview — iOS 2.0 (`@MainActor class UIView`)
@MainActor open class UIView: UIResponder {
    nonisolated public override init() {}
    public init(frame: CGRect) {}
    // doc: https://developer.apple.com/documentation/uikit/uiview/layerclass — iOS 2.0
    open class var layerClass: AnyClass { CALayer.self }
    public var layer: CALayer { fatalError() }
    open var frame: CGRect { get { fatalError() } set {} }
    open var bounds: CGRect { get { fatalError() } set {} }
    open var backgroundColor: UIColor? { get { fatalError() } set {} }
    open var isHidden: Bool { get { fatalError() } set {} }
    open var alpha: CGFloat { get { fatalError() } set {} }
    open var clipsToBounds: Bool { get { fatalError() } set {} }
    open var contentMode: UIView.ContentMode { get { fatalError() } set {} }
    public enum ContentMode: Int, Sendable { case scaleToFill, scaleAspectFit, scaleAspectFill, redraw, center }
    open func layoutSubviews() {}
    // doc: https://developer.apple.com/documentation/uikit/uiview/didmovetowindow() — iOS 2.0
    open func didMoveToWindow() {}
    open func setNeedsLayout() {}
}

// MARK: Images

// doc: https://developer.apple.com/documentation/uikit/uiimage — iOS 2.0 (not main-actor; Sendable)
open class UIImage: NSObject, @unchecked Sendable {
    public override init() {}
    public init?(data: Data) {}
    public init?(data: Data, scale: CGFloat) {}
    public init?(named name: String) {}
    public init?(systemName name: String) {}
    public init(cgImage: CGImage) {}
    public init(cgImage: CGImage, scale: CGFloat, orientation: UIImage.Orientation) {}
    open var size: CGSize { fatalError() }
    open var scale: CGFloat { fatalError() }
    open var cgImage: CGImage? { fatalError() }
    open var imageOrientation: UIImage.Orientation { fatalError() }
    public enum Orientation: Int, Sendable { case up, down, left, right, upMirrored, downMirrored, leftMirrored, rightMirrored }
    // doc: https://developer.apple.com/documentation/uikit/uiimage/jpegdata(compressionquality:)
    open func jpegData(compressionQuality: CGFloat) -> Data? { fatalError() }
    open func pngData() -> Data? { fatalError() }
    open func draw(in rect: CGRect) {}
    open func draw(at point: CGPoint) {}
    // doc: https://developer.apple.com/documentation/uikit/uiimage/preparingthumbnail(of:) — iOS 15.0
    open func preparingThumbnail(of size: CGSize) -> UIImage? { fatalError() }
}

// doc: https://developer.apple.com/documentation/uikit/uigraphicsrendererformat — iOS 10.0
open class UIGraphicsRendererFormat: NSObject {
    public override init() {}
    public class func `default`() -> Self { fatalError() }
    // doc: https://developer.apple.com/documentation/uikit/uigraphicsrendererformat/preferred() — iOS 11.0
    public class func preferred() -> Self { fatalError() }
}
// doc: https://developer.apple.com/documentation/uikit/uigraphicsimagerendererformat — iOS 10.0
open class UIGraphicsImageRendererFormat: UIGraphicsRendererFormat, @unchecked Sendable {
    open var scale: CGFloat { get { fatalError() } set {} }
    open var opaque: Bool { get { fatalError() } set {} }
}
open class UIGraphicsImageRendererContext: NSObject {
    open var currentImage: UIImage { fatalError() }
    open func fill(_ rect: CGRect) {}
}
// doc: https://developer.apple.com/documentation/uikit/uigraphicsimagerenderer — iOS 10.0 (Sendable)
open class UIGraphicsImageRenderer: NSObject, @unchecked Sendable {
    public init(size: CGSize) {}
    // doc: https://developer.apple.com/documentation/uikit/uigraphicsimagerenderer/init(size:format:) — iOS 10.0
    public init(size: CGSize, format: UIGraphicsImageRendererFormat) {}
    // doc: https://developer.apple.com/documentation/uikit/uigraphicsimagerenderer/image(actions:) — iOS 10.0
    open func image(actions: (UIGraphicsImageRendererContext) -> Void) -> UIImage { fatalError() }
    open func jpegData(withCompressionQuality compressionQuality: CGFloat, actions: (UIGraphicsImageRendererContext) -> Void) -> Data { fatalError() }
    open func pngData(actions: (UIGraphicsImageRendererContext) -> Void) -> Data { fatalError() }
}

// MARK: Colours

// doc: https://developer.apple.com/documentation/uikit/uicolor — iOS 2.0 (not main-actor; Sendable). System colours: iOS 13.
open class UIColor: NSObject, @unchecked Sendable {
    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {}
    public init(white: CGFloat, alpha: CGFloat) {}
    open class var systemBackground: UIColor { fatalError() }
    open class var secondarySystemBackground: UIColor { fatalError() }
    open class var tertiarySystemBackground: UIColor { fatalError() }
    open class var systemGroupedBackground: UIColor { fatalError() }
    open class var secondarySystemGroupedBackground: UIColor { fatalError() }
    open class var tertiarySystemGroupedBackground: UIColor { fatalError() }
    open class var systemFill: UIColor { fatalError() }
    open class var secondarySystemFill: UIColor { fatalError() }
    open class var tertiarySystemFill: UIColor { fatalError() }
    open class var quaternarySystemFill: UIColor { fatalError() }
    open class var label: UIColor { fatalError() }
    open class var secondaryLabel: UIColor { fatalError() }
    open class var tertiaryLabel: UIColor { fatalError() }
    open class var quaternaryLabel: UIColor { fatalError() }
    open class var placeholderText: UIColor { fatalError() }
    open class var separator: UIColor { fatalError() }
    open class var opaqueSeparator: UIColor { fatalError() }
    open class var link: UIColor { fatalError() }
    open class var systemGray: UIColor { fatalError() }
    open class var systemGray2: UIColor { fatalError() }
    open class var systemGray3: UIColor { fatalError() }
    open class var systemGray4: UIColor { fatalError() }
    open class var systemGray5: UIColor { fatalError() }
    open class var systemGray6: UIColor { fatalError() }
    open class var systemRed: UIColor { fatalError() }
    open class var systemGreen: UIColor { fatalError() }
    open class var systemBlue: UIColor { fatalError() }
    open class var systemOrange: UIColor { fatalError() }
    open class var systemYellow: UIColor { fatalError() }
    open class var white: UIColor { fatalError() }
    open class var black: UIColor { fatalError() }
    open class var clear: UIColor { fatalError() }
}

// MARK: Text input traits (used by SwiftUI modifiers)

// doc: https://developer.apple.com/documentation/uikit/uikeyboardtype
public enum UIKeyboardType: Int, Sendable {
    case `default`, asciiCapable, numbersAndPunctuation, URL, numberPad, phonePad, namePhonePad, emailAddress, decimalPad, twitter, webSearch,
         asciiCapableNumberPad
}
// doc: https://developer.apple.com/documentation/uikit/uitextcontenttype
public struct UITextContentType: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static var URL: UITextContentType { fatalError() }
    public static var name: UITextContentType { fatalError() }
    public static var givenName: UITextContentType { fatalError() }
    public static var familyName: UITextContentType { fatalError() }
    public static var nickname: UITextContentType { fatalError() }
    public static var organizationName: UITextContentType { fatalError() }
    public static var username: UITextContentType { fatalError() }
    public static var password: UITextContentType { fatalError() }
    public static var newPassword: UITextContentType { fatalError() }
    public static var oneTimeCode: UITextContentType { fatalError() }
    public static var emailAddress: UITextContentType { fatalError() }
    public static var telephoneNumber: UITextContentType { fatalError() }
}
public enum UITextAutocapitalizationType: Int, Sendable { case none, words, sentences, allCharacters }

// MARK: Haptics and pasteboard (old API; SwiftUI's `sensoryFeedback` is the first choice)

// from memory (iOS 10); `@MainActor` as every UIFeedbackGenerator
@MainActor open class UINotificationFeedbackGenerator: NSObject {
    nonisolated public override init() {}
    public enum FeedbackType: Int, Sendable { case success, warning, error }
    open func notificationOccurred(_ notificationType: FeedbackType) {}
    open func prepare() {}
}
// from memory (iOS 3)
open class UIPasteboard: NSObject {
    open class var general: UIPasteboard { fatalError() }
    open var string: String? { get { fatalError() } set {} }
}
