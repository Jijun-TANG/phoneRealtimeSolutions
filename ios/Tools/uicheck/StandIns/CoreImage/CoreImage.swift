//  CoreImage.swift — what Camera.swift and the QR code need.
@_exported import AppleFoundation

/// Stand-in for CoreVideo's pixel buffer (a camera frame).
public final class CVBuffer: @unchecked Sendable {}
public typealias CVImageBuffer = CVBuffer
public typealias CVPixelBuffer = CVImageBuffer

// doc: https://developer.apple.com/documentation/coreimage/cicontextoption/cacheintermediates — iOS 10.0
public struct CIContextOption: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static var cacheIntermediates: CIContextOption { fatalError() }
    public static var useSoftwareRenderer: CIContextOption { fatalError() }
    public static var workingColorSpace: CIContextOption { fatalError() }
}
public struct CIImageRepresentationOption: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}
/// ImageIO's constant, a CFString in the SDK. Declared with the type the app casts it to
/// (`kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption`): README, "Not checked".
public let kCGImageDestinationLossyCompressionQuality = CIImageRepresentationOption(rawValue: "kCGImageDestinationLossyCompressionQuality")
public let kCIInputScaleKey: String = "inputScale"
public let kCIInputAspectRatioKey: String = "inputAspectRatio"
public let kCIInputImageKey: String = "inputImage"

// from memory (iOS 5); thread-safe in the SDK
open class CIContext: NSObject, @unchecked Sendable {
    public override init() {}
    // doc: https://developer.apple.com/documentation/coreimage/cicontext/init(options:) — iOS 5.0
    public init(options: [CIContextOption: Any]?) {}
    // doc: https://developer.apple.com/documentation/coreimage/cicontext/jpegrepresentation(of:colorspace:options:) — iOS 10.0
    open func jpegRepresentation(of image: CIImage, colorSpace: CGColorSpace, options: [CIImageRepresentationOption: Any] = [:]) -> Data? { fatalError() }
    // doc: https://developer.apple.com/documentation/coreimage/cicontext/createcgimage(_:from:)
    open func createCGImage(_ image: CIImage, from fromRect: CGRect) -> CGImage? { fatalError() }
}
open class CIImage: NSObject, @unchecked Sendable {
    public init(cvPixelBuffer pixelBuffer: CVPixelBuffer) {}
    public init?(data: Data) {}
    public init(cgImage: CGImage) {}
    open var extent: CGRect { fatalError() }
    open func cropped(to rect: CGRect) -> CIImage { fatalError() }
    // doc: https://developer.apple.com/documentation/coreimage/ciimage/applyingfilter(_:parameters:) — iOS 8.0
    open func applyingFilter(_ filterName: String, parameters params: [String: Any]) -> CIImage { fatalError() }
    // doc: https://developer.apple.com/documentation/coreimage/ciimage/transformed(by:) — iOS 5.0
    open func transformed(by matrix: CGAffineTransform) -> CIImage { fatalError() }
}
public protocol CIFilterProtocol: AnyObject {
    var outputImage: CIImage? { get }
}
open class CIFilter: NSObject {
    public init?(name: String) {}
    open var outputImage: CIImage? { fatalError() }
    open func setValue(_ value: Any?, forKey key: String) {}
}
