//  QuartzCore.swift — CALayer, for the camera preview view.
@_exported import AppleFoundation

// from memory
open class CALayer: NSObject {
    public override init() {}
    open var frame: CGRect { get { fatalError() } set {} }
    open var bounds: CGRect { get { fatalError() } set {} }
    open var cornerRadius: CGFloat { get { fatalError() } set {} }
    open var masksToBounds: Bool { get { fatalError() } set {} }
}
