//  Additions+Look.swift — a length that grows with the text (Views/Answer/QuestionReview.swift).

// doc: https://developer.apple.com/documentation/swiftui/scaledmetric — iOS 14.0
@propertyWrapper public struct ScaledMetric<Value: BinaryFloatingPoint>: DynamicProperty {
    // doc: https://developer.apple.com/documentation/swiftui/scaledmetric/init(wrappedvalue:) — iOS 14.0
    nonisolated public init(wrappedValue: Value) {}
    public var wrappedValue: Value { fatalError() }
}
