//  AppleFoundation.swift — what `import Foundation` gives on an Apple platform and not on Linux.
//  `check.sh` rewrites `import Foundation` to `import AppleFoundation` in the copy it compiles
//  (README, "Substitutions"). Every other stand-in re-exports this module, never Foundation itself:
//  a declaration here then hides the Linux one of the same name (URLSession, ifaddrs, sockaddr).

@_exported import Foundation
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking
#endif

// MARK: URLSession — Linux has no `bytes(for:)` and a read-only `waitsForConnectivity`

// from memory (iOS 7); `waitsForConnectivity` iOS 11
public final class URLSessionConfiguration: NSObject, @unchecked Sendable {
    public class var `default`: URLSessionConfiguration { fatalError() }
    public class var ephemeral: URLSessionConfiguration { fatalError() }
    public var waitsForConnectivity: Bool { get { fatalError() } set {} }
    public var timeoutIntervalForRequest: TimeInterval { get { fatalError() } set {} }
    public var timeoutIntervalForResource: TimeInterval { get { fatalError() } set {} }
    public var requestCachePolicy: URLRequest.CachePolicy { get { fatalError() } set {} }
    public var urlCache: URLCache? { get { fatalError() } set {} }
    public var httpAdditionalHeaders: [AnyHashable: Any]? { get { fatalError() } set {} }
    public var allowsCellularAccess: Bool { get { fatalError() } set {} }
    public var httpShouldSetCookies: Bool { get { fatalError() } set {} }
    public var httpCookieStorage: HTTPCookieStorage? { get { fatalError() } set {} }
    public var httpMaximumConnectionsPerHost: Int { get { fatalError() } set {} }
}

public protocol URLSessionTaskDelegate: NSObjectProtocol, Sendable {}

// from memory; the async forms are iOS 15
// doc: https://developer.apple.com/documentation/foundation/urlsession/bytes(for:delegate:) — iOS 15.0
public final class URLSession: NSObject, @unchecked Sendable {
    public class var shared: URLSession { fatalError() }
    public init(configuration: URLSessionConfiguration) {}
    public var configuration: URLSessionConfiguration { fatalError() }
    public func data(for request: URLRequest, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) { fatalError() }
    public func data(from url: URL, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) { fatalError() }
    public func upload(for request: URLRequest, from bodyData: Data, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (Data, URLResponse) { fatalError() }
    public func bytes(for request: URLRequest, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (URLSession.AsyncBytes, URLResponse) { fatalError() }
    public func bytes(from url: URL, delegate: (any URLSessionTaskDelegate)? = nil) async throws -> (URLSession.AsyncBytes, URLResponse) { fatalError() }
    public func invalidateAndCancel() {}
    public func finishTasksAndInvalidate() {}

    public struct AsyncBytes: AsyncSequence, Sendable {
        public typealias Element = UInt8
        public struct AsyncIterator: AsyncIteratorProtocol {
            public mutating func next() async throws -> UInt8? { fatalError() }
        }
        public func makeAsyncIterator() -> AsyncIterator { fatalError() }
        public var lines: AsyncLineSequence<AsyncBytes> { fatalError() }
    }
}

// from memory (iOS 15)
public struct AsyncLineSequence<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    public typealias Element = String
    public struct AsyncIterator: AsyncIteratorProtocol {
        public mutating func next() async throws -> String? { fatalError() }
    }
    public func makeAsyncIterator() -> AsyncIterator { fatalError() }
}
extension AsyncLineSequence: Sendable where Base: Sendable {}

// doc: https://developer.apple.com/documentation/foundation/url/documentsdirectory — iOS 16.0
// doc: https://developer.apple.com/documentation/foundation/url/applicationsupportdirectory — iOS 16.0
extension URL {
    public static var applicationSupportDirectory: URL { fatalError() }
    public static var documentsDirectory: URL { fatalError() }
    public static var temporaryDirectory: URL { fatalError() }
    public static var cachesDirectory: URL { fatalError() }
}

// MARK: Core Foundation — toll-free bridging cannot be written on Linux (README, "Not checked")

public typealias CFTypeRef = AnyObject
/// `[String: Any] as CFDictionary` is an upcast here; in the SDK it is a bridge to a class.
public typealias CFDictionary = [AnyHashable: Any]
public typealias OSStatus = Int32

// MARK: Core Graphics — Linux Foundation has CGFloat, CGPoint, CGSize and CGRect only

// from memory
public struct CGAffineTransform: Sendable, Equatable {
    public init() {}
    public init(scaleX sx: CGFloat, y sy: CGFloat) {}
    public init(translationX tx: CGFloat, y ty: CGFloat) {}
    public init(rotationAngle angle: CGFloat) {}
    public static var identity: CGAffineTransform { fatalError() }
    public func scaledBy(x sx: CGFloat, y sy: CGFloat) -> CGAffineTransform { fatalError() }
    public func translatedBy(x tx: CGFloat, y ty: CGFloat) -> CGAffineTransform { fatalError() }
    public func rotated(by angle: CGFloat) -> CGAffineTransform { fatalError() }
}
public final class CGColorSpace: @unchecked Sendable {
    public init?(name: String) {}
    public static var sRGB: String { fatalError() }      // CFString in the SDK
    public static var displayP3: String { fatalError() }  // CFString in the SDK
}
public func CGColorSpaceCreateDeviceRGB() -> CGColorSpace { fatalError() }
public final class CGImage: @unchecked Sendable {
    public var width: Int { fatalError() }
    public var height: Int { fatalError() }
}
public final class CGColor: @unchecked Sendable {}

// MARK: Darwin — the C names `Relay/RelayModeView.swift` uses, with Darwin's shapes (BSD `sa_len`)

public struct sockaddr {
    public var sa_len: UInt8
    public var sa_family: UInt8
}
public struct ifaddrs {
    public var ifa_next: UnsafeMutablePointer<ifaddrs>!
    public var ifa_name: UnsafeMutablePointer<CChar>!
    public var ifa_flags: UInt32
    public var ifa_addr: UnsafeMutablePointer<sockaddr>!
    public var ifa_netmask: UnsafeMutablePointer<sockaddr>!
}
public func getifaddrs(_ list: UnsafeMutablePointer<UnsafeMutablePointer<ifaddrs>?>!) -> Int32 { fatalError() }
public func freeifaddrs(_ list: UnsafeMutablePointer<ifaddrs>!) {}
public func getnameinfo(_ address: UnsafePointer<sockaddr>!, _ addressLength: socklen_t, _ host: UnsafeMutablePointer<CChar>!,
                        _ hostLength: socklen_t, _ service: UnsafeMutablePointer<CChar>!, _ serviceLength: socklen_t,
                        _ flags: Int32) -> Int32 { fatalError() }
public var AF_INET: Int32 { 2 }
public var AF_INET6: Int32 { 30 }
public var NI_MAXHOST: Int32 { 1025 }
public var NI_NUMERICHOST: Int32 { 2 }
