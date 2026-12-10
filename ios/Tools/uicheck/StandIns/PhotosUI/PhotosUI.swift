//  PhotosUI.swift — the system photo picker.
@_exported import SwiftUI

// doc: https://developer.apple.com/documentation/photosui/phpickerfilter-swift.struct — iOS 14.0
public struct PHPickerFilter: Equatable, Hashable, Sendable {
    // doc: https://developer.apple.com/documentation/photosui/phpickerfilter-swift.struct/images — iOS 14.0
    public static var images: PHPickerFilter { fatalError() }
    public static var videos: PHPickerFilter { fatalError() }
    public static var livePhotos: PHPickerFilter { fatalError() }
    public static var screenshots: PHPickerFilter { fatalError() }
    public static func any(of subfilters: [PHPickerFilter]) -> PHPickerFilter { fatalError() }
    public static func not(_ filter: PHPickerFilter) -> PHPickerFilter { fatalError() }
}

/// Stand-in for CoreTransferable's protocol: only `Data` is declared transferable here.
public protocol Transferable {}
extension Data: Transferable {}

// doc: https://developer.apple.com/documentation/photosui/photospickeritem — iOS 16.0
public struct PhotosPickerItem: Equatable, Hashable, Sendable {
    public var itemIdentifier: String? { fatalError() }
    // doc: https://developer.apple.com/documentation/photosui/photospickeritem/loadtransferable(type:) — iOS 16.0
    public func loadTransferable<T: Transferable>(type: T.Type) async throws -> sending T? { fatalError() }
    public struct EncodingDisambiguationPolicy: Equatable, Hashable, Sendable {
        public static var automatic: EncodingDisambiguationPolicy { fatalError() }
        public static var current: EncodingDisambiguationPolicy { fatalError() }
        public static var compatible: EncodingDisambiguationPolicy { fatalError() }
    }
}

// doc: https://developer.apple.com/documentation/photosui/photospicker — iOS 16.0 (`@MainActor @preconcurrency struct`)
@MainActor @preconcurrency public struct PhotosPicker<Label: View>: View {
    public var body: Never { fatalError() }
    // doc: https://developer.apple.com/documentation/photosui/photospicker/init(selection:matching:preferreditemencoding:label:) — iOS 16.0
    // The label closure is `@Sendable`: it must not read main-actor state (the model, @State). Build it from constants.
    @preconcurrency nonisolated public init(selection: Binding<PhotosPickerItem?>, matching filter: PHPickerFilter? = nil,
                                            preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy = .automatic,
                                            @ViewBuilder label: @Sendable () -> Label) {}
}
extension PhotosPicker where Label == Text {
    nonisolated public init(_ titleKey: LocalizedStringKey, selection: Binding<PhotosPickerItem?>, matching filter: PHPickerFilter? = nil,
                            preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy = .automatic) {}
    nonisolated public init<S: StringProtocol>(_ title: S, selection: Binding<PhotosPickerItem?>, matching filter: PHPickerFilter? = nil,
                                               preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy = .automatic) {}
}

extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/photospicker(ispresented:selection:matching:preferreditemencoding:) — iOS 16.0
    nonisolated public func photosPicker(isPresented: Binding<Bool>, selection: Binding<PhotosPickerItem?>, matching filter: PHPickerFilter? = nil,
                                         preferredItemEncoding: PhotosPickerItem.EncodingDisambiguationPolicy = .automatic) -> some View { self }
}
