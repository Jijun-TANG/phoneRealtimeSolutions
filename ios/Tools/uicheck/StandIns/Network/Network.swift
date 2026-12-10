//  Network.swift — the listener and connections of Relay/HTTPServer.swift (Relay mode, untouched files).
//  Signatures from the documentation pages cited; handlers are `@Sendable` as documented.
@_exported import AppleFoundation

// doc: https://developer.apple.com/documentation/network/nwerror — iOS 12.0
public enum NWError: Error, Equatable, Sendable {
    case posix(Int32)
    case dns(Int32)
    case tls(Int32)
}

public enum NWEndpoint: Hashable, Sendable {
    public struct Port: Hashable, RawRepresentable, ExpressibleByIntegerLiteral, Sendable {
        public var rawValue: UInt16
        public init?(rawValue: UInt16) { self.rawValue = rawValue }
        public init?(_ string: String) { fatalError() }
        public init(integerLiteral value: UInt16) { self.rawValue = value }
        public static var any: Port { fatalError() }
        public static var http: Port { fatalError() }
        public static var https: Port { fatalError() }
    }
    public enum Host: Hashable, ExpressibleByStringLiteral, Sendable {
        case name(String)
        public init(_ string: String) { self = .name(string) }
        public init(stringLiteral value: String) { self = .name(value) }
    }
    case hostPort(host: NWEndpoint.Host, port: NWEndpoint.Port)
    case service(name: String, type: String, domain: String)
}

public final class NWParameters: @unchecked Sendable {
    // doc: https://developer.apple.com/documentation/network/nwparameters/tcp — iOS 12.0
    public class var tcp: NWParameters { fatalError() }
    public class var udp: NWParameters { fatalError() }
    // doc: https://developer.apple.com/documentation/network/nwparameters/allowlocalendpointreuse — iOS 12.0
    public var allowLocalEndpointReuse: Bool { get { fatalError() } set {} }
    public var includePeerToPeer: Bool { get { fatalError() } set {} }
}

// doc: https://developer.apple.com/documentation/network/nwconnection — iOS 12.0 (`final class`, Sendable)
public final class NWConnection: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case setup
        case waiting(NWError)
        case preparing
        case ready
        case failed(NWError)
        case cancelled
    }
    public final class ContentContext: @unchecked Sendable {
        public static var defaultMessage: ContentContext { fatalError() }
        public static var finalMessage: ContentContext { fatalError() }
        public static var defaultStream: ContentContext { fatalError() }
    }
    public enum SendCompletion: Sendable {
        // doc: https://developer.apple.com/documentation/network/nwconnection/sendcompletion/contentprocessed(_:) — iOS 12.0
        case contentProcessed(@Sendable (NWError?) -> Void)
        case idempotent
    }
    public init(host: NWEndpoint.Host, port: NWEndpoint.Port, using: NWParameters) {}
    public var stateUpdateHandler: (@Sendable (NWConnection.State) -> Void)? { get { fatalError() } set {} }
    public var state: NWConnection.State { fatalError() }
    // doc: https://developer.apple.com/documentation/network/nwconnection/start(queue:) — iOS 12.0
    public func start(queue: DispatchQueue) {}
    public func cancel() {}
    public func forceCancel() {}
    // doc: https://developer.apple.com/documentation/network/nwconnection/receive(minimumincompletelength:maximumlength:completion:) — iOS 12.0
    public func receive(minimumIncompleteLength: Int, maximumLength: Int,
                        completion: @escaping @Sendable (Data?, NWConnection.ContentContext?, Bool, NWError?) -> Void) {}
    // doc: https://developer.apple.com/documentation/network/nwconnection/send(content:contentcontext:iscomplete:completion:)-5ecuz — iOS 12.0
    public func send(content: Data?, contentContext: NWConnection.ContentContext = .defaultMessage, isComplete: Bool = true,
                     completion: NWConnection.SendCompletion) {}
    // doc: https://developer.apple.com/documentation/network/nwconnection/send(content:contentcontext:iscomplete:completion:)-3mfmt — iOS 12.0
    public func send<Content: DataProtocol>(content: Content?, contentContext: NWConnection.ContentContext = .defaultMessage, isComplete: Bool = true,
                                            completion: NWConnection.SendCompletion) {}
}

// doc: https://developer.apple.com/documentation/network/nwlistener — iOS 12.0 (`final class`, Sendable)
public final class NWListener: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case setup
        case waiting(NWError)
        case ready
        case failed(NWError)
        case cancelled
    }
    public struct Service: Equatable, Sendable {
        // doc: https://developer.apple.com/documentation/network/nwlistener/service-swift.struct/init(name:type:domain:txtrecord:)-1lb30 — iOS 12.0
        public init(name: String? = nil, type: String, domain: String? = nil, txtRecord: Data? = nil) {}
    }
    // doc: https://developer.apple.com/documentation/network/nwlistener/init(using:on:) — iOS 12.0
    public init(using: NWParameters, on: NWEndpoint.Port = .any) throws {}
    // doc: https://developer.apple.com/documentation/network/nwlistener/service-swift.property — iOS 12.0
    public var service: NWListener.Service? { get { fatalError() } set {} }
    public var port: NWEndpoint.Port? { fatalError() }
    // doc: https://developer.apple.com/documentation/network/nwlistener/stateupdatehandler — iOS 12.0
    public var stateUpdateHandler: (@Sendable (NWListener.State) -> Void)? { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/network/nwlistener/newconnectionhandler — iOS 12.0
    public var newConnectionHandler: (@Sendable (NWConnection) -> Void)? { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/network/nwlistener/start(queue:) — iOS 12.0
    public func start(queue: DispatchQueue) {}
    public func cancel() {}
}
