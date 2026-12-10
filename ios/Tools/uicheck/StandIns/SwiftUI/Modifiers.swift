//  Modifiers.swift — the everyday view modifiers. All `nonisolated`, as documented.
//  Not declared because deprecated: foregroundColor, cornerRadius, accentColor, onChange(of:perform:),
//  overlay(_:alignment:), background(_:alignment:), edgesIgnoringSafeArea, autocapitalization,
//  disableAutocorrection, animation(_:) without a value, accessibility(label:) and its family.
//  Use: foregroundStyle, clipShape(.rect(cornerRadius:)), tint, onChange(of:) { } / { old, new in },
//  overlay { } / background { }, ignoresSafeArea, textInputAutocapitalization, autocorrectionDisabled.

// MARK: Layout

extension View {
    // from memory (iOS 13)
    nonisolated public func padding(_ insets: EdgeInsets) -> some View { self }
    nonisolated public func padding(_ edges: Edge.Set = .all, _ length: CGFloat? = nil) -> some View { self }
    nonisolated public func padding(_ length: CGFloat) -> some View { self }
    nonisolated public func frame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    nonisolated public func frame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, maxWidth: CGFloat? = nil, minHeight: CGFloat? = nil,
                                  idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    nonisolated public func fixedSize() -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/fixedsize(horizontal:vertical:) — iOS 13.0
    nonisolated public func fixedSize(horizontal: Bool, vertical: Bool) -> some View { self }
    nonisolated public func layoutPriority(_ value: Double) -> some View { self }
    nonisolated public func offset(x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    nonisolated public func position(x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    nonisolated public func zIndex(_ value: Double) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/aspectratio(_:contentmode:) — iOS 13.0
    nonisolated public func aspectRatio(_ aspectRatio: CGFloat? = nil, contentMode: ContentMode) -> some View { self }
    nonisolated public func aspectRatio(_ aspectRatio: CGSize, contentMode: ContentMode) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/scaledtofit() — iOS 13.0
    nonisolated public func scaledToFit() -> some View { self }
    nonisolated public func scaledToFill() -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/ignoressafearea(_:edges:) — iOS 14.0
    nonisolated public func ignoresSafeArea(_ regions: SafeAreaRegions = .all, edges: Edge.Set = .all) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/safeareainset(edge:alignment:spacing:content:) — iOS 15.0
    nonisolated public func safeAreaInset<V: View>(edge: VerticalEdge, alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil,
                                                   @ViewBuilder content: () -> V) -> some View { self }
    nonisolated public func safeAreaInset<V: View>(edge: HorizontalEdge, alignment: VerticalAlignment = .center, spacing: CGFloat? = nil,
                                                   @ViewBuilder content: () -> V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/safeareapadding(_:_:) — iOS 17.0
    nonisolated public func safeAreaPadding(_ edges: Edge.Set = .all, _ length: CGFloat? = nil) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/containerrelativeframe(_:alignment:) — iOS 17.0
    nonisolated public func containerRelativeFrame(_ axes: Axis.Set, alignment: Alignment = .center) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/ongeometrychange(for:of:action:) — iOS 16.0
    @preconcurrency nonisolated public func onGeometryChange<T: Equatable & Sendable>(for type: T.Type, of transform: @escaping @Sendable (GeometryProxy) -> T,
                                                                                    action: @escaping (T) -> Void) -> some View { self }
}

// MARK: Drawing

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/foregroundstyle(_:) — iOS 15.0
    nonisolated public func foregroundStyle<S: ShapeStyle>(_ style: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/foregroundstyle(_:_:) — iOS 15.0
    nonisolated public func foregroundStyle<S1: ShapeStyle, S2: ShapeStyle>(_ primary: S1, _ secondary: S2) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/tint(_:) — iOS 15.0 (Color?), iOS 16.0 (any ShapeStyle)
    nonisolated public func tint(_ tint: Color?) -> some View { self }
    nonisolated public func tint<S: ShapeStyle>(_ tint: S?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/background(_:ignoressafeareaedges:) — iOS 15.0
    nonisolated public func background<S: ShapeStyle>(_ style: S, ignoresSafeAreaEdges edges: Edge.Set = .all) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/background(_:in:fillstyle:) — iOS 15.0
    nonisolated public func background<S: ShapeStyle, T: Shape>(_ style: S, in shape: T, fillStyle: FillStyle = FillStyle()) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/background(alignment:content:) — iOS 15.0
    nonisolated public func background<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/overlay(alignment:content:) — iOS 15.0
    nonisolated public func overlay<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/overlay(_:in:fillstyle:) — iOS 15.0
    nonisolated public func overlay<S: ShapeStyle, T: Shape>(_ style: S, in shape: T, fillStyle: FillStyle = FillStyle()) -> some View { self }
    nonisolated public func overlay<S: ShapeStyle>(_ style: S, ignoresSafeAreaEdges edges: Edge.Set = .all) -> some View { self }
    nonisolated public func mask<Mask: View>(alignment: Alignment = .center, @ViewBuilder _ mask: () -> Mask) -> some View { self }
    nonisolated public func border<S: ShapeStyle>(_ content: S, width: CGFloat = 1) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/opacity(_:) — iOS 13.0
    nonisolated public func opacity(_ opacity: Double) -> some View { self }
    nonisolated public func hidden() -> some View { self }
    nonisolated public func clipped(antialiased: Bool = false) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/clipshape(_:style:) — iOS 13.0
    nonisolated public func clipShape<S: Shape>(_ shape: S, style: FillStyle = FillStyle()) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/contentshape(_:eofill:) — iOS 13.0
    nonisolated public func contentShape<S: Shape>(_ shape: S, eoFill: Bool = false) -> some View { self }
    nonisolated public func shadow(color: Color = Color(.sRGBLinear, white: 0, opacity: 0.33), radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    nonisolated public func blur(radius: CGFloat, opaque: Bool = false) -> some View { self }
    nonisolated public func scaleEffect(_ s: CGFloat, anchor: UnitPoint = .center) -> some View { self }
    nonisolated public func scaleEffect(x: CGFloat = 1.0, y: CGFloat = 1.0, anchor: UnitPoint = .center) -> some View { self }
    nonisolated public func rotationEffect(_ angle: Angle, anchor: UnitPoint = .center) -> some View { self }
    nonisolated public func compositingGroup() -> some View { self }
    nonisolated public func preferredColorScheme(_ colorScheme: ColorScheme?) -> some View { self }
}

// MARK: Text and symbols

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/font(_:) — iOS 13.0
    nonisolated public func font(_ font: Font?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/fontweight(_:) — iOS 16.0
    nonisolated public func fontWeight(_ weight: Font.Weight?) -> some View { self }
    nonisolated public func fontDesign(_ design: Font.Design?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/bold(_:) — iOS 16.0
    nonisolated public func bold(_ isActive: Bool = true) -> some View { self }
    nonisolated public func italic(_ isActive: Bool = true) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/monospaced(_:) — iOS 16.0
    nonisolated public func monospaced(_ isActive: Bool = true) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/monospaceddigit() — iOS 15.0
    nonisolated public func monospacedDigit() -> some View { self }
    nonisolated public func lineLimit(_ number: Int?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/linelimit(_:reservesspace:) — iOS 16.0
    nonisolated public func lineLimit(_ limit: Int, reservesSpace: Bool) -> some View { self }
    nonisolated public func lineSpacing(_ lineSpacing: CGFloat) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/multilinetextalignment(_:) — iOS 13.0
    nonisolated public func multilineTextAlignment(_ alignment: TextAlignment) -> some View { self }
    nonisolated public func minimumScaleFactor(_ factor: CGFloat) -> some View { self }
    nonisolated public func truncationMode(_ mode: Text.TruncationMode) -> some View { self }
    nonisolated public func textCase(_ textCase: Text.Case?) -> some View { self }
    nonisolated public func allowsTightening(_ flag: Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/textselection(_:) — iOS 15.0
    nonisolated public func textSelection<S: TextSelectability>(_ selectability: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/privacysensitive(_:) — iOS 15.0
    nonisolated public func privacySensitive(_ sensitive: Bool = true) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/redacted(reason:) — iOS 14.0
    nonisolated public func redacted(reason: RedactionReasons) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/dynamictypesize(_:) — iOS 15.0
    nonisolated public func dynamicTypeSize(_ size: DynamicTypeSize) -> some View { self }
    nonisolated public func dynamicTypeSize<T: RangeExpression>(_ range: T) -> some View where T.Bound == DynamicTypeSize { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/imagescale(_:) — iOS 13.0
    nonisolated public func imageScale(_ scale: Image.Scale) -> some View { self }
    nonisolated public func symbolRenderingMode(_ mode: SymbolRenderingMode?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/symbolvariant(_:) — iOS 15.0
    nonisolated public func symbolVariant(_ variant: SymbolVariants) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/contenttransition(_:) — iOS 16.0
    nonisolated public func contentTransition(_ transition: ContentTransition) -> some View { self }
}
public protocol TextSelectability {}
public struct EnabledTextSelectability: TextSelectability {}
public struct DisabledTextSelectability: TextSelectability {}
extension TextSelectability where Self == EnabledTextSelectability { public static var enabled: EnabledTextSelectability { fatalError() } }
extension TextSelectability where Self == DisabledTextSelectability { public static var disabled: DisabledTextSelectability { fatalError() } }
public struct RedactionReasons: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let placeholder = RedactionReasons(rawValue: 1)
    public static let privacy = RedactionReasons(rawValue: 2)
}

// MARK: Events and tasks

// doc: https://developer.apple.com/documentation/swiftui/sensoryfeedback — iOS 17.0
public struct SensoryFeedback: Equatable, Sendable {
    public static var success: SensoryFeedback { fatalError() }
    public static var warning: SensoryFeedback { fatalError() }
    public static var error: SensoryFeedback { fatalError() }
    public static var selection: SensoryFeedback { fatalError() }
    public static var increase: SensoryFeedback { fatalError() }
    public static var decrease: SensoryFeedback { fatalError() }
    public static var start: SensoryFeedback { fatalError() }
    public static var stop: SensoryFeedback { fatalError() }
    public static var alignment: SensoryFeedback { fatalError() }
    public static var levelChange: SensoryFeedback { fatalError() }
    public static var impact: SensoryFeedback { fatalError() }
    public static func impact(weight: SensoryFeedback.Weight = .medium, intensity: Double = 1.0) -> SensoryFeedback { fatalError() }
    public static func impact(flexibility: SensoryFeedback.Flexibility, intensity: Double = 1.0) -> SensoryFeedback { fatalError() }
    public struct Weight: Equatable, Sendable {
        public static var light: Weight { fatalError() }
        public static var medium: Weight { fatalError() }
        public static var heavy: Weight { fatalError() }
    }
    public struct Flexibility: Equatable, Sendable {
        public static var rigid: Flexibility { fatalError() }
        public static var solid: Flexibility { fatalError() }
        public static var soft: Flexibility { fatalError() }
    }
}

extension View {
    // from memory (iOS 13)
    nonisolated public func onAppear(perform action: (() -> Void)? = nil) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/ondisappear(perform:) — iOS 13.0
    nonisolated public func onDisappear(perform action: (() -> Void)? = nil) -> some View { self }

    // doc: https://developer.apple.com/documentation/swiftui/view/task(name:priority:file:line:_:) — iOS 15.0
    // doc: https://developer.apple.com/documentation/swiftui/view/task(id:name:priority:file:line:_:) — iOS 15.0
    // Today's documentation shows `name:` (a no-op before iOS 26.4), `file:`, `line:` and an action typed
    // `sending @escaping @isolated(any) () async -> Void`. Declared here is the form every Xcode 16–26 SDK
    // accepts: no `name:`, and the older, stricter closure type `@Sendable () async -> Void`. The documentation
    // does not show it, but the SDK marks the closure `@_inheritActorContext`: written in a view, it runs on
    // the main actor (so `model.x = …` needs no `await` inside `.task { }`).
    nonisolated public func task(priority: TaskPriority = .userInitiated, @_inheritActorContext _ action: @escaping @Sendable () async -> Void) -> some View { self }
    nonisolated public func task<T: Equatable>(id value: T, priority: TaskPriority = .userInitiated,
                                               @_inheritActorContext _ action: @escaping @Sendable () async -> Void) -> some View { self }

    // doc: https://developer.apple.com/documentation/swiftui/view/onchange(of:initial:_:)-8wgw9 — iOS 17.0 (no parameters)
    nonisolated public func onChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping () -> Void) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/onchange(of:initial:_:)-4psgg — iOS 17.0 (old value, new value)
    nonisolated public func onChange<V: Equatable>(of value: V, initial: Bool = false, _ action: @escaping (V, V) -> Void) -> some View { self }

    // doc: https://developer.apple.com/documentation/swiftui/view/onopenurl(perform:) — iOS 14.0
    nonisolated public func onOpenURL(perform action: @escaping (URL) -> ()) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/ontapgesture(count:perform:) — iOS 13.0
    nonisolated public func onTapGesture(count: Int = 1, perform action: @escaping () -> Void) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/onlongpressgesture(minimumduration:maximumdistance:perform:onpressingchanged:) — iOS 13.0
    nonisolated public func onLongPressGesture(minimumDuration: Double = 0.5, maximumDistance: CGFloat = 10, perform action: @escaping () -> Void,
                                               onPressingChanged: ((Bool) -> Void)? = nil) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/disabled(_:) — iOS 13.0
    nonisolated public func disabled(_ disabled: Bool) -> some View { self }
    nonisolated public func allowsHitTesting(_ enabled: Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/id(_:) — iOS 13.0
    nonisolated public func id<ID: Hashable>(_ id: ID) -> some View { self }

    // doc: https://developer.apple.com/documentation/swiftui/view/sensoryfeedback(_:trigger:) — iOS 17.0
    nonisolated public func sensoryFeedback<T: Equatable>(_ feedback: SensoryFeedback, trigger: T) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/sensoryfeedback(_:trigger:condition:) — iOS 17.0
    nonisolated public func sensoryFeedback<T: Equatable>(_ feedback: SensoryFeedback, trigger: T, condition: @escaping (T, T) -> Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/sensoryfeedback(trigger:_:)-7r5v7 — iOS 17.0 (old value, new value)
    nonisolated public func sensoryFeedback<T: Equatable>(trigger: T, _ feedback: @escaping (T, T) -> SensoryFeedback?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/sensoryfeedback(trigger:_:)-7neyl — iOS 17.0 (no parameters)
    nonisolated public func sensoryFeedback<T: Equatable>(trigger: T, _ feedback: @escaping () -> SensoryFeedback?) -> some View { self }

    // doc: https://developer.apple.com/documentation/swiftui/view/animation(_:value:) — iOS 13.0
    nonisolated public func animation<V: Equatable>(_ animation: Animation?, value: V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/transition(_:)-5h5h0 — iOS 13.0
    nonisolated public func transition(_ t: AnyTransition) -> some View { self }
}

// MARK: Lists and scrolling

public struct ScrollIndicatorVisibility: Equatable, Sendable {
    public static var automatic: ScrollIndicatorVisibility { fatalError() }
    public static var visible: ScrollIndicatorVisibility { fatalError() }
    public static var hidden: ScrollIndicatorVisibility { fatalError() }
    public static var never: ScrollIndicatorVisibility { fatalError() }
}
public struct ScrollBounceBehavior: Sendable {
    public static var automatic: ScrollBounceBehavior { fatalError() }
    public static var always: ScrollBounceBehavior { fatalError() }
    public static var basedOnSize: ScrollBounceBehavior { fatalError() }
}
public struct ContentMarginPlacement: Sendable {
    public static var automatic: ContentMarginPlacement { fatalError() }
    public static var scrollContent: ContentMarginPlacement { fatalError() }
    public static var scrollIndicators: ContentMarginPlacement { fatalError() }
}
public struct ListSectionSpacing: Sendable {
    public static var `default`: ListSectionSpacing { fatalError() }
    public static var compact: ListSectionSpacing { fatalError() }
    public static func custom(_ spacing: CGFloat) -> ListSectionSpacing { fatalError() }
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/swipeactions(edge:allowsfullswipe:content:) — iOS 15.0
    nonisolated public func swipeActions<T: View>(edge: HorizontalEdge = .trailing, allowsFullSwipe: Bool = true, @ViewBuilder content: () -> T) -> some View { self }
    nonisolated public func deleteDisabled(_ isDisabled: Bool) -> some View { self }
    nonisolated public func moveDisabled(_ isDisabled: Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listrowinsets(_:) — iOS 13.0
    nonisolated public func listRowInsets(_ insets: EdgeInsets?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listrowbackground(_:) — iOS 13.0
    nonisolated public func listRowBackground<V: View>(_ view: V?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listrowseparator(_:edges:) — iOS 15.0
    nonisolated public func listRowSeparator(_ visibility: Visibility, edges: VerticalEdge.Set = .all) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listrowspacing(_:) — iOS 15.0
    nonisolated public func listRowSpacing(_ spacing: CGFloat?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listsectionspacing(_:) — iOS 17.0
    nonisolated public func listSectionSpacing(_ spacing: ListSectionSpacing) -> some View { self }
    nonisolated public func listSectionSpacing(_ spacing: CGFloat) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/listitemtint(_:) — iOS 14.0
    nonisolated public func listItemTint(_ tint: Color?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/headerprominence(_:) — iOS 15.0
    nonisolated public func headerProminence(_ prominence: Prominence) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/badge(_:) — iOS 15.0
    nonisolated public func badge(_ count: Int) -> some View { self }
    nonisolated public func badge(_ label: Text?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/scrollcontentbackground(_:) — iOS 16.0
    nonisolated public func scrollContentBackground(_ visibility: Visibility) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/scrollindicators(_:axes:) — iOS 16.0
    nonisolated public func scrollIndicators(_ visibility: ScrollIndicatorVisibility, axes: Axis.Set = [.vertical, .horizontal]) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/scrollbouncebehavior(_:axes:) — iOS 16.4
    nonisolated public func scrollBounceBehavior(_ behavior: ScrollBounceBehavior, axes: Axis.Set = [.vertical]) -> some View { self }
    nonisolated public func scrollDisabled(_ disabled: Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/defaultscrollanchor(_:) — iOS 17.0
    nonisolated public func defaultScrollAnchor(_ anchor: UnitPoint?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/contentmargins(_:_:for:) — iOS 17.0
    nonisolated public func contentMargins(_ edges: Edge.Set = .all, _ length: CGFloat?, for placement: ContentMarginPlacement = .automatic) -> some View { self }
    nonisolated public func labelsHidden() -> some View { self }
}

// MARK: Accessibility

public struct AccessibilityTraits: SetAlgebra, Sendable {
    public init() {}
    public static var isButton: AccessibilityTraits { fatalError() }
    public static var isHeader: AccessibilityTraits { fatalError() }
    public static var isSelected: AccessibilityTraits { fatalError() }
    public static var isLink: AccessibilityTraits { fatalError() }
    public static var isImage: AccessibilityTraits { fatalError() }
    public static var isStaticText: AccessibilityTraits { fatalError() }
    public static var updatesFrequently: AccessibilityTraits { fatalError() }
    public static var isSummaryElement: AccessibilityTraits { fatalError() }
    public static var isModal: AccessibilityTraits { fatalError() }
    public func contains(_ member: AccessibilityTraits) -> Bool { fatalError() }
    public func union(_ other: AccessibilityTraits) -> AccessibilityTraits { fatalError() }
    public func intersection(_ other: AccessibilityTraits) -> AccessibilityTraits { fatalError() }
    public func symmetricDifference(_ other: AccessibilityTraits) -> AccessibilityTraits { fatalError() }
    @discardableResult public mutating func insert(_ newMember: AccessibilityTraits) -> (inserted: Bool, memberAfterInsert: AccessibilityTraits) { fatalError() }
    @discardableResult public mutating func remove(_ member: AccessibilityTraits) -> AccessibilityTraits? { fatalError() }
    @discardableResult public mutating func update(with newMember: AccessibilityTraits) -> AccessibilityTraits? { fatalError() }
    public mutating func formUnion(_ other: AccessibilityTraits) {}
    public mutating func formIntersection(_ other: AccessibilityTraits) {}
    public mutating func formSymmetricDifference(_ other: AccessibilityTraits) {}
}
public struct AccessibilityChildBehavior: Hashable, Sendable {
    public static var ignore: AccessibilityChildBehavior { fatalError() }
    public static var contain: AccessibilityChildBehavior { fatalError() }
    public static var combine: AccessibilityChildBehavior { fatalError() }
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilitylabel(_:) — iOS 14.0
    nonisolated public func accessibilityLabel(_ label: Text) -> some View { self }
    nonisolated public func accessibilityLabel(_ labelKey: LocalizedStringKey) -> some View { self }
    nonisolated public func accessibilityLabel<S: StringProtocol>(_ label: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilityhint(_:) — iOS 14.0
    nonisolated public func accessibilityHint(_ hint: Text) -> some View { self }
    nonisolated public func accessibilityHint(_ hintKey: LocalizedStringKey) -> some View { self }
    nonisolated public func accessibilityHint<S: StringProtocol>(_ hint: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilityvalue(_:) — iOS 14.0
    nonisolated public func accessibilityValue(_ valueDescription: Text) -> some View { self }
    nonisolated public func accessibilityValue(_ valueKey: LocalizedStringKey) -> some View { self }
    nonisolated public func accessibilityValue<S: StringProtocol>(_ value: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilityhidden(_:) — iOS 14.0
    nonisolated public func accessibilityHidden(_ hidden: Bool) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilityaddtraits(_:) — iOS 14.0
    nonisolated public func accessibilityAddTraits(_ traits: AccessibilityTraits) -> some View { self }
    nonisolated public func accessibilityRemoveTraits(_ traits: AccessibilityTraits) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/accessibilityelement(children:) — iOS 13.0
    nonisolated public func accessibilityElement(children: AccessibilityChildBehavior = .ignore) -> some View { self }
    nonisolated public func accessibilityIdentifier(_ identifier: String) -> some View { self }
    nonisolated public func accessibilitySortPriority(_ sortPriority: Double) -> some View { self }
}
