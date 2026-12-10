//  State.swift — the property wrappers and the environment.

// MARK: Binding

// from memory; the initialiser is
// doc: https://developer.apple.com/documentation/swiftui/binding/init(get:set:) — iOS 13.0
@propertyWrapper @dynamicMemberLookup public struct Binding<Value> {
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { self }
    /// As documented: both closures are `@Sendable`. In a view they do NOT inherit the main actor,
    /// so `Binding(get: { model.x }, …)` is an error here (README, "Stricter than the SDK may be").
    @preconcurrency public init(get: @escaping @isolated(any) @Sendable () -> Value, set: @escaping @isolated(any) @Sendable (Value) -> Void) {}
    public static func constant(_ value: Value) -> Binding<Value> { fatalError() }
    public subscript<Subject>(dynamicMember keyPath: WritableKeyPath<Value, Subject>) -> Binding<Subject> { fatalError() }
    public init?(_ base: Binding<Value?>) {}
    public init<V>(_ base: Binding<V>) where Value == V? {}
}
extension Binding: @unchecked Sendable where Value: Sendable {}
extension Binding: Identifiable where Value: Identifiable {
    public var id: Value.ID { fatalError() }
}

// MARK: State

public protocol DynamicProperty {}

// doc: https://developer.apple.com/documentation/swiftui/state/init(wrappedvalue:) — iOS 13.0
@propertyWrapper public struct State<Value>: DynamicProperty {
    public init(wrappedValue value: Value) {}
    public init(initialValue value: Value) {}
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: Binding<Value> { fatalError() }
}
extension State where Value: ExpressibleByNilLiteral {
    public init() {}
}
extension State: Sendable where Value: Sendable {}

// doc: https://developer.apple.com/documentation/swiftui/bindable — iOS 17.0
@dynamicMemberLookup @propertyWrapper public struct Bindable<Value> {
    public var wrappedValue: Value
    public var projectedValue: Bindable<Value> { self }
    public init(wrappedValue: Value) where Value: AnyObject, Value: Observable { self.wrappedValue = wrappedValue }
    public init(_ wrappedValue: Value) where Value: AnyObject, Value: Observable { self.wrappedValue = wrappedValue }
    public subscript<Subject>(dynamicMember keyPath: ReferenceWritableKeyPath<Value, Subject>) -> Binding<Subject> where Value: AnyObject { fatalError() }
}
extension Bindable: Identifiable where Value: Identifiable {
    public var id: Value.ID { fatalError() }
}
extension Bindable: Sendable where Value: Sendable {}

// doc: https://developer.apple.com/documentation/swiftui/focusstate — iOS 15.0
@propertyWrapper public struct FocusState<Value: Hashable>: DynamicProperty {
    @propertyWrapper public struct Binding {
        public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
        public var projectedValue: FocusState<Value>.Binding { self }
        init(_standIn: Never) {}
    }
    public var wrappedValue: Value { get { fatalError() } nonmutating set {} }
    public var projectedValue: FocusState<Value>.Binding { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/focusstate/init() — iOS 15.0
    public init() where Value == Bool {}
    public init<T: Hashable>() where Value == T? {}
}

// MARK: Environment

// doc: https://developer.apple.com/documentation/swiftui/environment/init(_:) — iOS 13.0; the Observable forms iOS 17.0
@propertyWrapper public struct Environment<Value>: DynamicProperty {
    public init(_ keyPath: KeyPath<EnvironmentValues, Value>) {}
    public init(_ objectType: Value.Type) where Value: AnyObject, Value: Observable {}
    public init<T: AnyObject & Observable>(_ objectType: T.Type) where Value == T? {}
    public var wrappedValue: Value { fatalError() }
}

public struct EnvironmentValues {
    public init() {}
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/dismiss — iOS 15.0
    public var dismiss: DismissAction { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/scenephase — iOS 14.0
    public var scenePhase: ScenePhase { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/openurl — iOS 14.0 (`@MainActor @preconcurrency var`)
    @MainActor @preconcurrency public var openURL: OpenURLAction { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/colorscheme — iOS 13.0
    public var colorScheme: ColorScheme { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/dynamictypesize — iOS 15.0
    public var dynamicTypeSize: DynamicTypeSize { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/horizontalsizeclass — iOS 13.0
    public var horizontalSizeClass: UserInterfaceSizeClass? { get { fatalError() } set {} }
    public var verticalSizeClass: UserInterfaceSizeClass? { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/isenabled — iOS 13.0
    public var isEnabled: Bool { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityreducemotion — iOS 13.0
    public var accessibilityReduceMotion: Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/accessibilityvoiceoverenabled — iOS 15.0
    public var accessibilityVoiceOverEnabled: Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/issearching — iOS 15.0
    public var isSearching: Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/dismisssearch — iOS 15.0
    public var dismissSearch: DismissSearchAction { fatalError() }
    // from memory (iOS 13)
    public var locale: Locale { get { fatalError() } set {} }
    public var displayScale: CGFloat { get { fatalError() } set {} }
    public var font: Font? { get { fatalError() } set {} }
}

// doc: https://developer.apple.com/documentation/swiftui/dismissaction — iOS 15.0 (`@MainActor @preconcurrency struct`)
@MainActor @preconcurrency public struct DismissAction: Sendable {
    // doc: https://developer.apple.com/documentation/swiftui/dismissaction/callasfunction() — iOS 15.0
    @MainActor @preconcurrency public func callAsFunction() {}
}
// doc: https://developer.apple.com/documentation/swiftui/openurlaction — iOS 14.0 (`@MainActor @preconcurrency struct`)
@MainActor @preconcurrency public struct OpenURLAction: Sendable {
    // doc: https://developer.apple.com/documentation/swiftui/openurlaction/callasfunction(_:) — iOS 14.0
    @MainActor @preconcurrency public func callAsFunction(_ url: URL) {}
}
// from memory (iOS 15)
@MainActor @preconcurrency public struct DismissSearchAction: Sendable {
    @MainActor @preconcurrency public func callAsFunction() {}
}

// from memory
public enum ColorScheme: Hashable, Sendable, CaseIterable { case light, dark }
public enum UserInterfaceSizeClass: Hashable, Sendable { case compact, regular }
public enum DynamicTypeSize: Hashable, Comparable, CaseIterable, Sendable {
    case xSmall, small, medium, large, xLarge, xxLarge, xxxLarge
    case accessibility1, accessibility2, accessibility3, accessibility4, accessibility5
    public var isAccessibilitySize: Bool { fatalError() }
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/environment(_:_:) — iOS 13.0
    nonisolated public func environment<V>(_ keyPath: WritableKeyPath<EnvironmentValues, V>, _ value: V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/environment(_:) — iOS 17.0
    nonisolated public func environment<T: AnyObject & Observable>(_ object: T?) -> some View { self }
}
