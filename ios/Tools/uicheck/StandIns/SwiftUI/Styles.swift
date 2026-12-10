//  Styles.swift — button, picker, list, label, toggle, text-field, progress, form and tab-view styles.
//  From memory (iOS 13–16). `.buttonStyle(.bordered)` resolves through `extension PrimitiveButtonStyle where
//  Self == BorderedButtonStyle`, as in the SDK.

// MARK: Buttons

public struct ButtonStyleConfiguration {
    public struct Label: _Leaf {}
    public var role: ButtonRole? { fatalError() }
    public var label: ButtonStyleConfiguration.Label { fatalError() }
    public var isPressed: Bool { fatalError() }
}
@MainActor @preconcurrency public protocol ButtonStyle {
    associatedtype Body: View
    @ViewBuilder @MainActor @preconcurrency func makeBody(configuration: Self.Configuration) -> Self.Body
    typealias Configuration = ButtonStyleConfiguration
}
public struct PrimitiveButtonStyleConfiguration {
    public struct Label: _Leaf {}
    public var role: ButtonRole? { fatalError() }
    public var label: PrimitiveButtonStyleConfiguration.Label { fatalError() }
    public func trigger() {}
}
@MainActor @preconcurrency public protocol PrimitiveButtonStyle {
    associatedtype Body: View
    @ViewBuilder @MainActor @preconcurrency func makeBody(configuration: Self.Configuration) -> Self.Body
    typealias Configuration = PrimitiveButtonStyleConfiguration
}
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/buttonstyle(_:) — iOS 13.0
    nonisolated public func buttonStyle<S: ButtonStyle>(_ style: S) -> some View { self }
    nonisolated public func buttonStyle<S: PrimitiveButtonStyle>(_ style: S) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/buttonbordershape(_:) — iOS 15.0
    nonisolated public func buttonBorderShape(_ shape: ButtonBorderShape) -> some View { self }
    nonisolated public func controlSize(_ controlSize: ControlSize) -> some View { self }
}
public struct ButtonBorderShape: Equatable, Sendable {
    public static var automatic: ButtonBorderShape { fatalError() }
    public static var capsule: ButtonBorderShape { fatalError() }
    public static var roundedRectangle: ButtonBorderShape { fatalError() }
    public static var circle: ButtonBorderShape { fatalError() }
    public static func roundedRectangle(radius: CGFloat) -> ButtonBorderShape { fatalError() }
}
// doc: https://developer.apple.com/documentation/swiftui/controlsize — iOS 15.0 (`extraLarge` iOS 17.0)
public enum ControlSize: CaseIterable, Hashable, Sendable { case mini, small, regular, large, extraLarge }

public struct DefaultButtonStyle: PrimitiveButtonStyle {
    nonisolated public init() {}
    public func makeBody(configuration: Configuration) -> some View { EmptyView() }
}
extension PrimitiveButtonStyle where Self == DefaultButtonStyle { @MainActor @preconcurrency public static var automatic: DefaultButtonStyle { DefaultButtonStyle() } }
public struct BorderlessButtonStyle: PrimitiveButtonStyle {
    nonisolated public init() {}
    public func makeBody(configuration: Configuration) -> some View { EmptyView() }
}
// doc: https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/borderless — iOS 13.0 (`nonisolated static var`; `plain` is `@MainActor @preconcurrency`)
extension PrimitiveButtonStyle where Self == BorderlessButtonStyle { nonisolated public static var borderless: BorderlessButtonStyle { BorderlessButtonStyle() } }
public struct PlainButtonStyle: PrimitiveButtonStyle {
    nonisolated public init() {}
    public func makeBody(configuration: Configuration) -> some View { EmptyView() }
}
extension PrimitiveButtonStyle where Self == PlainButtonStyle { @MainActor @preconcurrency public static var plain: PlainButtonStyle { PlainButtonStyle() } }
public struct BorderedButtonStyle: PrimitiveButtonStyle {
    nonisolated public init() {}
    public func makeBody(configuration: Configuration) -> some View { EmptyView() }
}
// doc: https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/bordered — iOS 15.0 (`nonisolated static var`; `plain` is `@MainActor @preconcurrency`)
extension PrimitiveButtonStyle where Self == BorderedButtonStyle { nonisolated public static var bordered: BorderedButtonStyle { BorderedButtonStyle() } }
public struct BorderedProminentButtonStyle: PrimitiveButtonStyle {
    nonisolated public init() {}
    public func makeBody(configuration: Configuration) -> some View { EmptyView() }
}
// doc: https://developer.apple.com/documentation/swiftui/primitivebuttonstyle/borderedprominent — iOS 15.0 (`nonisolated static var`; `plain` is `@MainActor @preconcurrency`)
extension PrimitiveButtonStyle where Self == BorderedProminentButtonStyle { nonisolated public static var borderedProminent: BorderedProminentButtonStyle { BorderedProminentButtonStyle() } }

// MARK: Pickers

@MainActor @preconcurrency public protocol PickerStyle {}
public struct DefaultPickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == DefaultPickerStyle { @MainActor @preconcurrency public static var automatic: DefaultPickerStyle { DefaultPickerStyle() } }
public struct SegmentedPickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == SegmentedPickerStyle { @MainActor @preconcurrency public static var segmented: SegmentedPickerStyle { SegmentedPickerStyle() } }
public struct MenuPickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == MenuPickerStyle { @MainActor @preconcurrency public static var menu: MenuPickerStyle { MenuPickerStyle() } }
public struct InlinePickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == InlinePickerStyle { @MainActor @preconcurrency public static var inline: InlinePickerStyle { InlinePickerStyle() } }
public struct WheelPickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == WheelPickerStyle { @MainActor @preconcurrency public static var wheel: WheelPickerStyle { WheelPickerStyle() } }
public struct NavigationLinkPickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == NavigationLinkPickerStyle { @MainActor @preconcurrency public static var navigationLink: NavigationLinkPickerStyle { NavigationLinkPickerStyle() } }
public struct PalettePickerStyle: PickerStyle { nonisolated public init() {} }
extension PickerStyle where Self == PalettePickerStyle { @MainActor @preconcurrency public static var palette: PalettePickerStyle { PalettePickerStyle() } }
extension View {
    nonisolated public func pickerStyle<S: PickerStyle>(_ style: S) -> some View { self }
}

// MARK: Lists

@MainActor @preconcurrency public protocol ListStyle {}
public struct DefaultListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == DefaultListStyle { @MainActor @preconcurrency public static var automatic: DefaultListStyle { DefaultListStyle() } }
public struct PlainListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == PlainListStyle { @MainActor @preconcurrency public static var plain: PlainListStyle { PlainListStyle() } }
public struct GroupedListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == GroupedListStyle { @MainActor @preconcurrency public static var grouped: GroupedListStyle { GroupedListStyle() } }
public struct InsetListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == InsetListStyle { @MainActor @preconcurrency public static var inset: InsetListStyle { InsetListStyle() } }
public struct InsetGroupedListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == InsetGroupedListStyle { @MainActor @preconcurrency public static var insetGrouped: InsetGroupedListStyle { InsetGroupedListStyle() } }
public struct SidebarListStyle: ListStyle { nonisolated public init() {} }
extension ListStyle where Self == SidebarListStyle { @MainActor @preconcurrency public static var sidebar: SidebarListStyle { SidebarListStyle() } }
extension View {
    nonisolated public func listStyle<S: ListStyle>(_ style: S) -> some View { self }
}

// MARK: Labels

@MainActor @preconcurrency public protocol LabelStyle {}
public struct DefaultLabelStyle: LabelStyle { nonisolated public init() {} }
extension LabelStyle where Self == DefaultLabelStyle { @MainActor @preconcurrency public static var automatic: DefaultLabelStyle { DefaultLabelStyle() } }
public struct IconOnlyLabelStyle: LabelStyle { nonisolated public init() {} }
extension LabelStyle where Self == IconOnlyLabelStyle { @MainActor @preconcurrency public static var iconOnly: IconOnlyLabelStyle { IconOnlyLabelStyle() } }
public struct TitleOnlyLabelStyle: LabelStyle { nonisolated public init() {} }
extension LabelStyle where Self == TitleOnlyLabelStyle { @MainActor @preconcurrency public static var titleOnly: TitleOnlyLabelStyle { TitleOnlyLabelStyle() } }
public struct TitleAndIconLabelStyle: LabelStyle { nonisolated public init() {} }
extension LabelStyle where Self == TitleAndIconLabelStyle { @MainActor @preconcurrency public static var titleAndIcon: TitleAndIconLabelStyle { TitleAndIconLabelStyle() } }
extension View {
    nonisolated public func labelStyle<S: LabelStyle>(_ style: S) -> some View { self }
}

// MARK: Toggles

@MainActor @preconcurrency public protocol ToggleStyle {}
public struct DefaultToggleStyle: ToggleStyle { nonisolated public init() {} }
extension ToggleStyle where Self == DefaultToggleStyle { @MainActor @preconcurrency public static var automatic: DefaultToggleStyle { DefaultToggleStyle() } }
public struct SwitchToggleStyle: ToggleStyle { nonisolated public init() {} }
extension ToggleStyle where Self == SwitchToggleStyle { @MainActor @preconcurrency public static var `switch`: SwitchToggleStyle { SwitchToggleStyle() } }
public struct ButtonToggleStyle: ToggleStyle { nonisolated public init() {} }
extension ToggleStyle where Self == ButtonToggleStyle { @MainActor @preconcurrency public static var button: ButtonToggleStyle { ButtonToggleStyle() } }
extension View {
    nonisolated public func toggleStyle<S: ToggleStyle>(_ style: S) -> some View { self }
}

// MARK: Text fields

@MainActor @preconcurrency public protocol TextFieldStyle {}
public struct DefaultTextFieldStyle: TextFieldStyle { nonisolated public init() {} }
extension TextFieldStyle where Self == DefaultTextFieldStyle { @MainActor @preconcurrency public static var automatic: DefaultTextFieldStyle { DefaultTextFieldStyle() } }
public struct PlainTextFieldStyle: TextFieldStyle { nonisolated public init() {} }
extension TextFieldStyle where Self == PlainTextFieldStyle { @MainActor @preconcurrency public static var plain: PlainTextFieldStyle { PlainTextFieldStyle() } }
public struct RoundedBorderTextFieldStyle: TextFieldStyle { nonisolated public init() {} }
extension TextFieldStyle where Self == RoundedBorderTextFieldStyle { @MainActor @preconcurrency public static var roundedBorder: RoundedBorderTextFieldStyle { RoundedBorderTextFieldStyle() } }
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/textfieldstyle(_:) — iOS 13.0
    nonisolated public func textFieldStyle<S: TextFieldStyle>(_ style: S) -> some View { self }
}

// MARK: Progress views

@MainActor @preconcurrency public protocol ProgressViewStyle {}
public struct DefaultProgressViewStyle: ProgressViewStyle { nonisolated public init() {} }
extension ProgressViewStyle where Self == DefaultProgressViewStyle { @MainActor @preconcurrency public static var automatic: DefaultProgressViewStyle { DefaultProgressViewStyle() } }
public struct CircularProgressViewStyle: ProgressViewStyle { nonisolated public init() {} }
extension ProgressViewStyle where Self == CircularProgressViewStyle { @MainActor @preconcurrency public static var circular: CircularProgressViewStyle { CircularProgressViewStyle() } }
public struct LinearProgressViewStyle: ProgressViewStyle { nonisolated public init() {} }
extension ProgressViewStyle where Self == LinearProgressViewStyle { @MainActor @preconcurrency public static var linear: LinearProgressViewStyle { LinearProgressViewStyle() } }
extension View {
    nonisolated public func progressViewStyle<S: ProgressViewStyle>(_ style: S) -> some View { self }
}

// MARK: Forms

@MainActor @preconcurrency public protocol FormStyle {}
public struct AutomaticFormStyle: FormStyle { nonisolated public init() {} }
extension FormStyle where Self == AutomaticFormStyle { @MainActor @preconcurrency public static var automatic: AutomaticFormStyle { AutomaticFormStyle() } }
public struct GroupedFormStyle: FormStyle { nonisolated public init() {} }
extension FormStyle where Self == GroupedFormStyle { @MainActor @preconcurrency public static var grouped: GroupedFormStyle { GroupedFormStyle() } }
public struct ColumnsFormStyle: FormStyle { nonisolated public init() {} }
extension FormStyle where Self == ColumnsFormStyle { @MainActor @preconcurrency public static var columns: ColumnsFormStyle { ColumnsFormStyle() } }
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/formstyle(_:) — iOS 16.0
    nonisolated public func formStyle<S: FormStyle>(_ style: S) -> some View { self }
}

// MARK: Tab views

@MainActor @preconcurrency public protocol TabViewStyle {}
public struct DefaultTabViewStyle: TabViewStyle { nonisolated public init() {} }
extension TabViewStyle where Self == DefaultTabViewStyle { @MainActor @preconcurrency public static var automatic: DefaultTabViewStyle { DefaultTabViewStyle() } }
public struct PageTabViewStyle: TabViewStyle { nonisolated public init() {} }
extension TabViewStyle where Self == PageTabViewStyle { @MainActor @preconcurrency public static var page: PageTabViewStyle { PageTabViewStyle() } }
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/tabviewstyle(_:) — iOS 14.0
    nonisolated public func tabViewStyle<S: TabViewStyle>(_ style: S) -> some View { self }
}

// MARK: Disclosure groups

@MainActor @preconcurrency public protocol DisclosureGroupStyle {}
public struct AutomaticDisclosureGroupStyle: DisclosureGroupStyle { nonisolated public init() {} }
extension DisclosureGroupStyle where Self == AutomaticDisclosureGroupStyle { @MainActor @preconcurrency public static var automatic: AutomaticDisclosureGroupStyle { AutomaticDisclosureGroupStyle() } }
extension View {
    nonisolated public func disclosureGroupStyle<S: DisclosureGroupStyle>(_ style: S) -> some View { self }
}
