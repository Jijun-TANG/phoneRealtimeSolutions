//  Additions+Landscape.swift — key-value observation: Platform/Camera.swift watches its window scene.
//  Linux Foundation has none. Signatures copied from the interface file of the iPhoneOS 27.2 SDK.

// doc: https://developer.apple.com/documentation/foundation/nskeyvalueobservingoptions — iOS 2.0
public struct NSKeyValueObservingOptions: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let new = NSKeyValueObservingOptions(rawValue: 1)
    public static let old = NSKeyValueObservingOptions(rawValue: 2)
    public static let initial = NSKeyValueObservingOptions(rawValue: 4)
    public static let prior = NSKeyValueObservingOptions(rawValue: 8)
}
// doc: https://developer.apple.com/documentation/foundation/nskeyvalueobservedchange — iOS 8.0
public struct NSKeyValueObservedChange<Value> {
    public let newValue: Value?
    public let oldValue: Value?
    public let isPrior: Bool
}
extension NSKeyValueObservedChange: Sendable where Value: Sendable {}
// doc: https://developer.apple.com/documentation/foundation/nskeyvalueobservation — iOS 8.0
public final class NSKeyValueObservation: NSObject, @unchecked Sendable {
    public func invalidate() {}
}
public protocol _KeyValueCodingAndObserving {}
extension NSObject: _KeyValueCodingAndObserving {}
extension _KeyValueCodingAndObserving {
    @preconcurrency public func observe<Value>(_ keyPath: KeyPath<Self, Value>, options: NSKeyValueObservingOptions = [],
                                               changeHandler: @escaping @Sendable (Self, NSKeyValueObservedChange<Value>) -> Void)
        -> NSKeyValueObservation { fatalError() }
}
