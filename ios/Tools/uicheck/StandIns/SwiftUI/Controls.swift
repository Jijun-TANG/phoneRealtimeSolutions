//  Controls.swift — buttons, toggles, pickers, text fields, links, progress, disclosure, labeled content.
//  A title is a LocalizedStringKey (a literal) or any StringProtocol (a String variable): both forms are
//  declared, the LocalizedStringResource forms (iOS 16) are not.

// MARK: Button

// doc: https://developer.apple.com/documentation/swiftui/button/init(_:role:action:) — iOS 15.0
// (`@preconcurrency`, `action: @escaping @MainActor () -> Void`; the forms without a role are iOS 13)
public struct ButtonRole: Equatable, Sendable {
    public static var destructive: ButtonRole { fatalError() }
    public static var cancel: ButtonRole { fatalError() }
}
public struct Button<Label: View>: _Leaf {
    @preconcurrency nonisolated public init(action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> Label) {}
    @preconcurrency nonisolated public init(role: ButtonRole?, action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> Label) {}
}
extension Button where Label == Text {
    @preconcurrency nonisolated public init(_ titleKey: LocalizedStringKey, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init<S: StringProtocol>(_ title: S, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init(_ titleKey: LocalizedStringKey, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init<S: StringProtocol>(_ title: S, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
}
extension Button where Label == SwiftUI.Label<Text, Image> {
    // doc: https://developer.apple.com/documentation/swiftui/button/init(_:systemimage:action:) — iOS 14.0
    @preconcurrency nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init<S: StringProtocol>(_ title: S, systemImage: String, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
    @preconcurrency nonisolated public init<S: StringProtocol>(_ title: S, systemImage: String, role: ButtonRole?, action: @escaping @MainActor () -> Void) {}
}

// MARK: Toggle, Picker

// doc: https://developer.apple.com/documentation/swiftui/toggle/init(_:ison:) — iOS 13.0
public struct Toggle<Label: View>: _Leaf {
    nonisolated public init(isOn: Binding<Bool>, @ViewBuilder label: () -> Label) {}
}
extension Toggle where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, isOn: Binding<Bool>) {}
    nonisolated public init<S: StringProtocol>(_ title: S, isOn: Binding<Bool>) {}
}
extension Toggle where Label == SwiftUI.Label<Text, Image> {
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, isOn: Binding<Bool>) {}
    nonisolated public init<S: StringProtocol>(_ title: S, systemImage: String, isOn: Binding<Bool>) {}
}

// doc: https://developer.apple.com/documentation/swiftui/picker/init(_:selection:content:) — iOS 13.0
public struct Picker<Label: View, SelectionValue: Hashable, Content: View>: _Leaf {
    nonisolated public init(selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
}
extension Picker where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ title: S, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {}
}
extension Picker where Label == SwiftUI.Label<Text, Image> {
    nonisolated public init(_ titleKey: LocalizedStringKey, systemImage: String, selection: Binding<SelectionValue>, @ViewBuilder content: () -> Content) {}
}
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/tag(_:includeoptional:) — iOS 13.0 (`includeOptional` left out)
    nonisolated public func tag<V: Hashable>(_ tag: V) -> some View { self }
}

// MARK: Text input

// doc: https://developer.apple.com/documentation/swiftui/textfield/init(_:text:) — iOS 13.0
// doc: https://developer.apple.com/documentation/swiftui/textfield/init(_:text:axis:) — iOS 16.0
// doc: https://developer.apple.com/documentation/swiftui/textfield/init(_:text:prompt:) — iOS 15.0
public struct TextField<Label: View>: _Leaf {}
extension TextField where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>, prompt: Text?) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>, prompt: Text?) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>, axis: Axis) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>, axis: Axis) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>, prompt: Text?, axis: Axis) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>, prompt: Text?, axis: Axis) {}
    nonisolated public init<F: ParseableFormatStyle>(_ titleKey: LocalizedStringKey, value: Binding<F.FormatInput>, format: F, prompt: Text? = nil)
        where F.FormatOutput == String {}
}
// doc: https://developer.apple.com/documentation/swiftui/securefield/init(_:text:) — iOS 13.0
// doc: https://developer.apple.com/documentation/swiftui/securefield/init(_:text:prompt:) — iOS 15.0
public struct SecureField<Label: View>: _Leaf {}
extension SecureField where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, text: Binding<String>, prompt: Text?) {}
    nonisolated public init<S: StringProtocol>(_ title: S, text: Binding<String>, prompt: Text?) {}
}
// from memory (iOS 14)
public struct TextEditor: _Leaf {
    nonisolated public init(text: Binding<String>) {}
}

// doc: https://developer.apple.com/documentation/swiftui/textinputautocapitalization — iOS 15.0
public struct TextInputAutocapitalization: Sendable {
    public static var never: TextInputAutocapitalization { fatalError() }
    public static var words: TextInputAutocapitalization { fatalError() }
    public static var sentences: TextInputAutocapitalization { fatalError() }
    public static var characters: TextInputAutocapitalization { fatalError() }
}
// doc: https://developer.apple.com/documentation/swiftui/submitlabel — iOS 15.0
public struct SubmitLabel: Sendable {
    public static var done: SubmitLabel { fatalError() }
    public static var go: SubmitLabel { fatalError() }
    public static var send: SubmitLabel { fatalError() }
    public static var join: SubmitLabel { fatalError() }
    public static var route: SubmitLabel { fatalError() }
    public static var search: SubmitLabel { fatalError() }
    public static var `return`: SubmitLabel { fatalError() }
    public static var next: SubmitLabel { fatalError() }
    public static var `continue`: SubmitLabel { fatalError() }
}
public struct SubmitTriggers: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let text = SubmitTriggers(rawValue: 1)
    public static let search = SubmitTriggers(rawValue: 2)
}
// doc: https://developer.apple.com/documentation/swiftui/scrolldismisseskeyboardmode — iOS 16.0
public struct ScrollDismissesKeyboardMode: Hashable, Sendable {
    public static var automatic: ScrollDismissesKeyboardMode { fatalError() }
    public static var immediately: ScrollDismissesKeyboardMode { fatalError() }
    public static var interactively: ScrollDismissesKeyboardMode { fatalError() }
    public static var never: ScrollDismissesKeyboardMode { fatalError() }
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/textcontenttype(_:)-ufdv — iOS 13.0
    nonisolated public func textContentType(_ textContentType: UITextContentType?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/keyboardtype(_:) — iOS 13.0
    nonisolated public func keyboardType(_ type: UIKeyboardType) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/textinputautocapitalization(_:) — iOS 15.0
    nonisolated public func textInputAutocapitalization(_ autocapitalization: TextInputAutocapitalization?) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/autocorrectiondisabled(_:) — iOS 13.0
    nonisolated public func autocorrectionDisabled(_ disable: Bool = true) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/submitlabel(_:) — iOS 15.0
    nonisolated public func submitLabel(_ submitLabel: SubmitLabel) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/onsubmit(of:_:) — iOS 15.0
    nonisolated public func onSubmit(of triggers: SubmitTriggers = .text, _ action: @escaping () -> Void) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/scrolldismisseskeyboard(_:) — iOS 16.0
    nonisolated public func scrollDismissesKeyboard(_ mode: ScrollDismissesKeyboardMode) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/focused(_:equals:) — iOS 15.0
    nonisolated public func focused<Value: Hashable>(_ binding: FocusState<Value>.Binding, equals value: Value) -> some View { self }
    // doc: https://developer.apple.com/documentation/swiftui/view/focused(_:) — iOS 15.0
    nonisolated public func focused(_ condition: FocusState<Bool>.Binding) -> some View { self }
}

// MARK: Link, ProgressView, DisclosureGroup, LabeledContent, Menu

// from memory (iOS 14)
public struct Link<Label: View>: _Leaf {
    nonisolated public init(destination: URL, @ViewBuilder label: () -> Label) {}
}
extension Link where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, destination: URL) {}
    nonisolated public init<S: StringProtocol>(_ title: S, destination: URL) {}
}

// from memory (iOS 14)
public struct ProgressView<Label: View, CurrentValueLabel: View>: _Leaf {}
extension ProgressView where CurrentValueLabel == EmptyView {
    nonisolated public init() where Label == EmptyView {}
    nonisolated public init(@ViewBuilder label: () -> Label) {}
    nonisolated public init(_ titleKey: LocalizedStringKey) where Label == Text {}
    nonisolated public init<S: StringProtocol>(_ title: S) where Label == Text {}
    nonisolated public init<V: BinaryFloatingPoint>(value: V?, total: V = 1.0) where Label == EmptyView {}
    nonisolated public init<V: BinaryFloatingPoint>(_ titleKey: LocalizedStringKey, value: V?, total: V = 1.0) where Label == Text {}
}

// from memory (iOS 14)
public struct DisclosureGroup<Label: View, Content: View>: _Leaf {
    nonisolated public init(@ViewBuilder content: @escaping () -> Content, @ViewBuilder label: () -> Label) {}
    nonisolated public init(isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content, @ViewBuilder label: () -> Label) {}
}
extension DisclosureGroup where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, @ViewBuilder content: @escaping () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ label: S, @ViewBuilder content: @escaping () -> Content) {}
    nonisolated public init(_ titleKey: LocalizedStringKey, isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ label: S, isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {}
}

// doc: https://developer.apple.com/documentation/swiftui/labeledcontent/init(content:label:) — iOS 16.0
// doc: https://developer.apple.com/documentation/swiftui/labeledcontent/init(_:value:) — iOS 16.0
// doc: https://developer.apple.com/documentation/swiftui/labeledcontent/init(_:content:) — iOS 16.0
public struct LabeledContent<Label, Content> {}
extension LabeledContent: View where Label: View, Content: View {
    public var body: Never { fatalError() }
    nonisolated public init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
}
extension LabeledContent where Label == Text, Content: View {
    nonisolated public init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {}
}
extension LabeledContent where Label == Text, Content == Text {
    nonisolated public init<S: StringProtocol>(_ titleKey: LocalizedStringKey, value: S) {}
    nonisolated public init<S1: StringProtocol, S2: StringProtocol>(_ title: S1, value: S2) {}
    nonisolated public init<F: FormatStyle>(_ titleKey: LocalizedStringKey, value: F.FormatInput, format: F) where F.FormatInput: Equatable, F.FormatOutput == String {}
}

// doc: https://developer.apple.com/documentation/swiftui/menu/init(_:content:) — iOS 14.0
public struct Menu<Label: View, Content: View>: _Leaf {
    nonisolated public init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {}
}
extension Menu where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {}
    nonisolated public init<S: StringProtocol>(_ title: S, @ViewBuilder content: () -> Content) {}
}

// from memory (iOS 13)
public struct Stepper<Label: View>: _Leaf {}
extension Stepper where Label == Text {
    nonisolated public init<V: Strideable>(_ titleKey: LocalizedStringKey, value: Binding<V>, in bounds: ClosedRange<V>, step: V.Stride = 1) {}
    nonisolated public init<S: StringProtocol, V: Strideable>(_ title: S, value: Binding<V>, in bounds: ClosedRange<V>, step: V.Stride = 1) {}
}
public struct Slider<Label: View, ValueLabel: View>: _Leaf {}
extension Slider where Label == EmptyView, ValueLabel == EmptyView {
    nonisolated public init<V: BinaryFloatingPoint>(value: Binding<V>, in bounds: ClosedRange<V> = 0...1) where V.Stride: BinaryFloatingPoint {}
    nonisolated public init<V: BinaryFloatingPoint>(value: Binding<V>, in bounds: ClosedRange<V>, step: V.Stride) where V.Stride: BinaryFloatingPoint {}
}

// MARK: Timeline, empty states

// doc: https://developer.apple.com/documentation/swiftui/timelineview/init(_:content:) — iOS 15.0
public protocol TimelineSchedule {}
public struct AnimationTimelineSchedule: TimelineSchedule, Sendable {}
public struct PeriodicTimelineSchedule: TimelineSchedule, Sendable {}
public struct EveryMinuteTimelineSchedule: TimelineSchedule, Sendable {}
extension TimelineSchedule where Self == AnimationTimelineSchedule {
    public static var animation: AnimationTimelineSchedule { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/timelineschedule/animation(minimuminterval:paused:) — iOS 15.0
    public static func animation(minimumInterval: Double? = nil, paused: Bool = false) -> AnimationTimelineSchedule { fatalError() }
}
extension TimelineSchedule where Self == PeriodicTimelineSchedule {
    public static func periodic(from startDate: Date, by interval: TimeInterval) -> PeriodicTimelineSchedule { fatalError() }
}
extension TimelineSchedule where Self == EveryMinuteTimelineSchedule {
    public static var everyMinute: EveryMinuteTimelineSchedule { fatalError() }
}
public struct TimelineViewDefaultContext {
    public var date: Date { fatalError() }
}
public struct TimelineView<Schedule: TimelineSchedule, Content> {}
extension TimelineView: View where Content: View {
    public var body: Never { fatalError() }
    nonisolated public init(_ schedule: Schedule, @ViewBuilder content: @escaping (TimelineViewDefaultContext) -> Content) {}
}

// doc: https://developer.apple.com/documentation/swiftui/contentunavailableview — iOS 17.0
public struct ContentUnavailableView<Label: View, Description: View, Actions: View>: _Leaf {
    // doc: https://developer.apple.com/documentation/swiftui/contentunavailableview/init(label:description:actions:) — iOS 17.0
    nonisolated public init(@ViewBuilder label: () -> Label, @ViewBuilder description: () -> Description = { EmptyView() },
                            @ViewBuilder actions: () -> Actions = { EmptyView() }) {}
}
extension ContentUnavailableView where Label == SwiftUI.Label<Text, Image>, Description == Text?, Actions == EmptyView {
    // doc: https://developer.apple.com/documentation/swiftui/contentunavailableview/init(_:systemimage:description:) — iOS 17.0
    nonisolated public init(_ title: LocalizedStringKey, systemImage name: String, description: Text? = nil) {}
    nonisolated public init<S: StringProtocol>(_ title: S, systemImage name: String, description: Text? = nil) {}
}
public struct SearchUnavailableContent {
    public struct Label: _Leaf {}
    public struct Description: _Leaf {}
    public struct Actions: _Leaf {}
}
extension ContentUnavailableView where Label == SearchUnavailableContent.Label, Description == SearchUnavailableContent.Description,
                                       Actions == SearchUnavailableContent.Actions {
    // doc: https://developer.apple.com/documentation/swiftui/contentunavailableview/search — iOS 17.0
    nonisolated public static var search: ContentUnavailableView<SearchUnavailableContent.Label, SearchUnavailableContent.Description, SearchUnavailableContent.Actions> { fatalError() }
    // doc: https://developer.apple.com/documentation/swiftui/contentunavailableview/search(text:) — iOS 17.0
    nonisolated public static func search(text: String) -> ContentUnavailableView<Label, Description, Actions> { fatalError() }
}
