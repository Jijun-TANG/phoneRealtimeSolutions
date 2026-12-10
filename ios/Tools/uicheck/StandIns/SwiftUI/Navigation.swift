//  Navigation.swift — navigation stacks and links, tabs, toolbars, search.
//  Not declared because deprecated: NavigationView, NavigationLink(destination:isActive:), tabItem,
//  navigationBarTitle, navigationBarItems, `.navigationBarLeading` / `.navigationBarTrailing`, toolbar(_:for:).

// MARK: NavigationStack

public struct NavigationPath: Equatable {
    public init() {}
    public var count: Int { fatalError() }
    public var isEmpty: Bool { fatalError() }
    public mutating func append<V: Hashable>(_ value: V) {}
    public mutating func removeLast(_ k: Int = 1) {}
}

// doc: https://developer.apple.com/documentation/swiftui/navigationstack — iOS 16.0
public struct NavigationStack<Data, Root: View>: _Leaf {
    // doc: https://developer.apple.com/documentation/swiftui/navigationstack/init(root:) — iOS 16.0
    nonisolated public init(@ViewBuilder root: () -> Root) where Data == NavigationPath {}
    nonisolated public init(path: Binding<NavigationPath>, @ViewBuilder root: () -> Root) where Data == NavigationPath {}
    // doc: https://developer.apple.com/documentation/swiftui/navigationstack/init(path:root:) — iOS 16.0
    nonisolated public init(path: Binding<Data>, @ViewBuilder root: () -> Root)
        where Data: MutableCollection, Data: RandomAccessCollection, Data: RangeReplaceableCollection, Data.Element: Hashable {}
}

public struct NavigationLink<Label: View, Destination: View>: _Leaf {
    // doc: https://developer.apple.com/documentation/swiftui/navigationlink/init(destination:label:) — iOS 13.0
    nonisolated public init(@ViewBuilder destination: () -> Destination, @ViewBuilder label: () -> Label) {}
}
extension NavigationLink where Destination == Never {
    // doc: https://developer.apple.com/documentation/swiftui/navigationlink/init(value:label:) — iOS 16.0
    nonisolated public init<P: Hashable>(value: P?, @ViewBuilder label: () -> Label) {}
    // doc: https://developer.apple.com/documentation/swiftui/navigationlink/init(_:value:) — iOS 16.0
    nonisolated public init<P: Hashable>(_ titleKey: LocalizedStringKey, value: P?) where Label == Text {}
    nonisolated public init<S: StringProtocol, P: Hashable>(_ title: S, value: P?) where Label == Text {}
}
extension NavigationLink where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, @ViewBuilder destination: () -> Destination) {}
    nonisolated public init<S: StringProtocol>(_ title: S, @ViewBuilder destination: () -> Destination) {}
}

public struct NavigationBarItem: Sendable {
    public enum TitleDisplayMode: Hashable, Sendable { case automatic, inline, large }
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationdestination(for:destination:) — iOS 16.0
    nonisolated public func navigationDestination<D: Hashable, C: View>(for data: D.Type, @ViewBuilder destination: @escaping (D) -> C) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationdestination(ispresented:destination:) — iOS 16.0
    nonisolated public func navigationDestination<V: View>(isPresented: Binding<Bool>, @ViewBuilder destination: () -> V) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationdestination(item:destination:) — iOS 17.0
    nonisolated public func navigationDestination<D: Hashable, C: View>(item: Binding<D?>, @ViewBuilder destination: @escaping (D) -> C) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationtitle(_:) — iOS 14.0
    nonisolated public func navigationTitle(_ title: Text) -> some View { self }
    nonisolated public func navigationTitle(_ titleKey: LocalizedStringKey) -> some View { self }
    nonisolated public func navigationTitle<S: StringProtocol>(_ title: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationbartitledisplaymode(_:) — iOS 14.0
    nonisolated public func navigationBarTitleDisplayMode(_ displayMode: NavigationBarItem.TitleDisplayMode) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/navigationbarbackbuttonhidden(_:) — iOS 13.0
    nonisolated public func navigationBarBackButtonHidden(_ hidesBackButton: Bool = true) -> some View { self }
}

// MARK: Tabs (iOS 18)

// doc: https://developer.apple.com/documentation/swiftui/tabcontent — iOS 18.0 (`@MainActor @preconcurrency protocol TabContent<TabValue>`)
@MainActor @preconcurrency public protocol TabContent<TabValue> {
    associatedtype TabValue: Hashable
}
public struct _TupleTabContent<TabValue: Hashable>: TabContent {}
public struct DefaultTabLabel: _Leaf {}
public struct TabRole: Hashable, Sendable {
    public static var search: TabRole { fatalError() }
}

// doc: https://developer.apple.com/documentation/swiftui/tab — iOS 18.0
// A `Tab` in a `TabView(selection:)` needs `value:` of the selection's type: without it the tab's value
// type is `Never` and the builder rejects it.
public struct Tab<Value: Hashable, Content: View, Label: View>: TabContent {
    public typealias TabValue = Value
    // doc: https://developer.apple.com/documentation/swiftui/tab/init(value:content:label:) — iOS 18.0
    nonisolated public init(value: Value, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
    nonisolated public init(value: Value, role: TabRole?, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
}
extension Tab where Label == DefaultTabLabel {
    // doc: https://developer.apple.com/documentation/swiftui/tab/init(_:systemimage:value:content:) — iOS 18.0
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, value: Value, @ViewBuilder content: () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ title: S, systemImage: String, value: Value, @ViewBuilder content: () -> Content) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, value: Value, role: TabRole?, @ViewBuilder content: () -> Content) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, image: String, value: Value, @ViewBuilder content: () -> Content) {}
}
extension Tab where Value == Never, Label == DefaultTabLabel {
    // doc: https://developer.apple.com/documentation/swiftui/tab/init(_:systemimage:content:) — iOS 18.0
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, @ViewBuilder content: () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ title: S, systemImage: String, @ViewBuilder content: () -> Content) {}
}
extension TabContent {
    // doc: https://developer.apple.com/documentation/swiftui/tabcontent/badge(_:) — iOS 18.0
    nonisolated public func badge(_ count: Int) -> some TabContent<TabValue> { _TupleTabContent<TabValue>() }
    nonisolated public func badge(_ label: Text?) -> some TabContent<TabValue> { _TupleTabContent<TabValue>() }
}

// doc: https://developer.apple.com/documentation/swiftui/tabcontentbuilder — iOS 18.0
// (the SDK declares buildBlock for one to ten tabs; here the same rule — every tab's value type equals
// the selection's — through buildPartialBlock)
@resultBuilder public struct TabContentBuilder<TabValue: Hashable> {
    public struct Content<C>: _Leaf {}
    public static func buildExpression<C: TabContent>(_ content: C) -> C where C.TabValue == TabValue { content }
    public static func buildPartialBlock<C: TabContent>(first: C) -> C where C.TabValue == TabValue { first }
    public static func buildPartialBlock<A: TabContent, B: TabContent>(accumulated: A, next: B) -> _TupleTabContent<TabValue>
        where A.TabValue == TabValue, B.TabValue == TabValue { fatalError() }
    public static func buildIf<C: TabContent>(_ content: C?) -> _TupleTabContent<TabValue> where C.TabValue == TabValue { fatalError() }
    public static func buildEither<T: TabContent, F: TabContent>(first: T) -> _ConditionalContent<T, F> where T.TabValue == TabValue, F.TabValue == TabValue { fatalError() }
    public static func buildEither<T: TabContent, F: TabContent>(second: F) -> _ConditionalContent<T, F> where T.TabValue == TabValue, F.TabValue == TabValue { fatalError() }
}
extension _ConditionalContent: TabContent where TrueContent: TabContent, FalseContent: TabContent, TrueContent.TabValue == FalseContent.TabValue {
    public typealias TabValue = TrueContent.TabValue
}

// doc: https://developer.apple.com/documentation/swiftui/tabview — iOS 13.0
public struct TabView<SelectionValue: Hashable, Content: View>: _Leaf {
    // doc: https://developer.apple.com/documentation/swiftui/tabview/init(selection:content:) — iOS 18.0
    nonisolated public init<C: TabContent>(selection: Binding<SelectionValue>, @TabContentBuilder<SelectionValue> content: () -> C)
        where Content == TabContentBuilder<SelectionValue>.Content<C> {}
    nonisolated public init<C: TabContent>(@TabContentBuilder<Never> content: () -> C)
        where SelectionValue == Never, Content == TabContentBuilder<Never>.Content<C> {}
}
extension TabView where SelectionValue == Int {
    // doc: https://developer.apple.com/documentation/swiftui/tabview/init(content:) — iOS 13.0 (pages of plain views)
    nonisolated public init(@ViewBuilder content: () -> Content) {}
}

// MARK: Toolbar

// doc: https://developer.apple.com/documentation/swiftui/toolbaritemplacement — iOS 14.0
public struct ToolbarItemPlacement: Sendable {
    public static var automatic: ToolbarItemPlacement { fatalError() }
    public static var principal: ToolbarItemPlacement { fatalError() }
    public static var status: ToolbarItemPlacement { fatalError() }
    public static var primaryAction: ToolbarItemPlacement { fatalError() }
    public static var secondaryAction: ToolbarItemPlacement { fatalError() }
    public static var confirmationAction: ToolbarItemPlacement { fatalError() }
    public static var cancellationAction: ToolbarItemPlacement { fatalError() }
    public static var destructiveAction: ToolbarItemPlacement { fatalError() }
    public static var navigation: ToolbarItemPlacement { fatalError() }
    public static var topBarLeading: ToolbarItemPlacement { fatalError() }
    public static var topBarTrailing: ToolbarItemPlacement { fatalError() }
    public static var bottomBar: ToolbarItemPlacement { fatalError() }
    public static var keyboard: ToolbarItemPlacement { fatalError() }
}
@MainActor @preconcurrency public protocol ToolbarContent {}
public struct _TupleToolbarContent: ToolbarContent {}
// doc: https://developer.apple.com/documentation/swiftui/toolbaritem/init(placement:content:) — iOS 14.0
public struct ToolbarItem<ID, Content: View>: ToolbarContent {
    nonisolated public init(placement: ToolbarItemPlacement = .automatic, @ViewBuilder content: () -> Content) where ID == () {}
}
// doc: https://developer.apple.com/documentation/swiftui/toolbaritemgroup/init(placement:content:) — iOS 14.0
public struct ToolbarItemGroup<Content: View>: ToolbarContent {
    nonisolated public init(placement: ToolbarItemPlacement = .automatic, @ViewBuilder content: () -> Content) {}
}
@resultBuilder public struct ToolbarContentBuilder {
    public static func buildExpression<Content: ToolbarContent>(_ content: Content) -> Content { content }
    public static func buildBlock<Content: ToolbarContent>(_ content: Content) -> Content { content }
    public static func buildBlock<each Content: ToolbarContent>(_ content: repeat each Content) -> _TupleToolbarContent { fatalError() }
    public static func buildIf<Content: ToolbarContent>(_ content: Content?) -> _TupleToolbarContent { fatalError() }
    public static func buildEither<T: ToolbarContent, F: ToolbarContent>(first: T) -> _ConditionalContent<T, F> { fatalError() }
    public static func buildEither<T: ToolbarContent, F: ToolbarContent>(second: F) -> _ConditionalContent<T, F> { fatalError() }
}
extension _ConditionalContent: ToolbarContent where TrueContent: ToolbarContent, FalseContent: ToolbarContent {}
public struct ToolbarPlacement: Sendable {
    public static var automatic: ToolbarPlacement { fatalError() }
    public static var navigationBar: ToolbarPlacement { fatalError() }
    public static var tabBar: ToolbarPlacement { fatalError() }
    public static var bottomBar: ToolbarPlacement { fatalError() }
}
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/toolbar(content:) — iOS 14.0
    nonisolated public func toolbar<Content: ToolbarContent>(@ToolbarContentBuilder content: () -> Content) -> some View { self }
    nonisolated public func toolbar<Content: View>(@ViewBuilder content: () -> Content) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/toolbarvisibility(_:for:) — iOS 18.0
    nonisolated public func toolbarVisibility(_ visibility: Visibility, for bars: ToolbarPlacement...) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/toolbarbackground(_:for:) — iOS 16.0
    nonisolated public func toolbarBackground<S: ShapeStyle>(_ style: S, for bars: ToolbarPlacement...) -> some View { self }
}

// MARK: Search and refresh

// doc: https://developer.apple.com/documentation/swiftui/searchfieldplacement — iOS 15.0
public struct SearchFieldPlacement: Sendable {
    public static var automatic: SearchFieldPlacement { fatalError() }
    public static var toolbar: SearchFieldPlacement { fatalError() }
    public static var navigationBarDrawer: SearchFieldPlacement { fatalError() }
    public static func navigationBarDrawer(displayMode: NavigationBarDrawerDisplayMode) -> SearchFieldPlacement { fatalError() }
    public struct NavigationBarDrawerDisplayMode: Sendable {
        public static var automatic: NavigationBarDrawerDisplayMode { fatalError() }
        public static var always: NavigationBarDrawerDisplayMode { fatalError() }
    }
}
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/searchable(text:placement:prompt:) — iOS 15.0
    nonisolated public func searchable(text: Binding<String>, placement: SearchFieldPlacement = .automatic, prompt: Text? = nil) -> some View { self }
    nonisolated public func searchable(text: Binding<String>, placement: SearchFieldPlacement = .automatic, prompt: LocalizedStringKey) -> some View { self }
    nonisolated public func searchable<S: StringProtocol>(text: Binding<String>, placement: SearchFieldPlacement = .automatic, prompt: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/refreshable(action:) — iOS 15.0
    // The closure is `@Sendable` and does not run on the main actor: `await model.reload().value`.
    nonisolated public func refreshable(action: @escaping @Sendable () async -> Void) -> some View { self }
}
