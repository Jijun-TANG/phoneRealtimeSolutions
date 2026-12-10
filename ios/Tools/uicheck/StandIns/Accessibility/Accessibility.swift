//  Accessibility.swift — VoiceOver announcements. A file that posts one says `import Accessibility`.
@_exported import AppleFoundation

// doc: https://developer.apple.com/documentation/accessibility/accessibilitynotification — iOS 17.0
public enum AccessibilityNotification {
    // doc: https://developer.apple.com/documentation/accessibility/accessibilitynotification/announcement — iOS 17.0
    public struct Announcement {
        public init(_ announcement: String) {}
        public init(_ announcement: AttributedString) {}
        // doc: https://developer.apple.com/documentation/accessibility/accessibilitynotification/announcement/post() — iOS 17.0
        public func post() {}
    }
    public struct LayoutChanged { public init() {}; public func post() {} }
    public struct ScreenChanged { public init() {}; public func post() {} }
}
