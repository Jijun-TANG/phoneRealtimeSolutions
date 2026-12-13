//  Additions+Landscape.swift — turning a camera frame upright (Platform/Camera.swift).

// doc: https://developer.apple.com/documentation/imageio/cgimagepropertyorientation — iOS 4.0 (ImageIO, which Core Image re-exports)
public enum CGImagePropertyOrientation: UInt32, Sendable {
    case up = 1, upMirrored, down, downMirrored, leftMirrored, right, rightMirrored, left
}
extension CIImage {
    // doc: https://developer.apple.com/documentation/coreimage/ciimage/oriented(_:) — iOS 11.0
    public func oriented(_ orientation: CGImagePropertyOrientation) -> CIImage { fatalError() }
}
