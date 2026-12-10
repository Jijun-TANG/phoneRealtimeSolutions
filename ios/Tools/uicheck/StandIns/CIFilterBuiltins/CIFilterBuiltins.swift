//  CIFilterBuiltins.swift — stands for the submodule `CoreImage.CIFilterBuiltins`. A Swift package has no
//  submodules: `check.sh` rewrites `import CoreImage.CIFilterBuiltins` to `import CIFilterBuiltins`.
@_exported import CoreImage

// doc: https://developer.apple.com/documentation/coreimage/ciqrcodegenerator (`protocol CIQRCodeGenerator : CIFilterProtocol`) — iOS 13.0
public protocol CIQRCodeGenerator: CIFilterProtocol {
    var message: Data { get set }
    var correctionLevel: String { get set }
}
extension CIFilter {
    // from memory (iOS 13): `class func qrCodeGenerator() -> any CIFilter & CIQRCodeGenerator`
    public class func qrCodeGenerator() -> any CIFilter & CIQRCodeGenerator { fatalError() }
}
