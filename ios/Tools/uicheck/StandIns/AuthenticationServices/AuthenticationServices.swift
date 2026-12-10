//  AuthenticationServices.swift — Sign in with Apple (the SwiftUI button) and the web sign-in sheet.
//  A file that uses these says `import AuthenticationServices` next to `import SwiftUI`.
@_exported import SwiftUI

// MARK: Sign in with Apple

// doc: https://developer.apple.com/documentation/authenticationservices/asauthorization/scope — iOS 13.0
open class ASAuthorization: NSObject {
    public struct Scope: RawRepresentable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(_ rawValue: String) { self.rawValue = rawValue }
        public static var fullName: Scope { fatalError() }
        public static var email: Scope { fatalError() }
    }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorization/credential — iOS 13.0
    open var credential: any ASAuthorizationCredential { fatalError() }
}
public protocol ASAuthorizationCredential: NSObjectProtocol {}
open class ASAuthorizationRequest: NSObject {}
open class ASAuthorizationOpenIDRequest: ASAuthorizationRequest {
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationopenidrequest/requestedscopes — iOS 13.0
    open var requestedScopes: [ASAuthorization.Scope]? { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationopenidrequest/nonce — iOS 13.0
    open var nonce: String? { get { fatalError() } set {} }
    open var state: String? { get { fatalError() } set {} }
}
// doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidrequest — iOS 13.0
open class ASAuthorizationAppleIDRequest: ASAuthorizationOpenIDRequest {
    open var user: String? { get { fatalError() } set {} }
}
open class ASAuthorizationAppleIDCredential: NSObject, ASAuthorizationCredential {
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidcredential/user — iOS 13.0
    open var user: String { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidcredential/identitytoken — iOS 13.0
    open var identityToken: Data? { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidcredential/authorizationcode — iOS 13.0
    open var authorizationCode: Data? { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidcredential/email — iOS 13.0
    open var email: String? { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationappleidcredential/fullname — iOS 13.0
    open var fullName: PersonNameComponents? { fatalError() }
    open var state: String? { fatalError() }
}

// doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationerror-swift.struct — iOS 13.0
public struct ASAuthorizationError: CustomNSError, Hashable, Error, Sendable {
    public static var errorDomain: String { fatalError() }
    public var code: ASAuthorizationError.Code { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/asauthorizationerror-swift.struct/code — iOS 13.0
    // (later cases — notInteractive 15.0 and newer ones — are left out)
    public enum Code: Int, Hashable, Sendable {
        case unknown = 1000, canceled, invalidResponse, notHandled, failed
    }
    public static var unknown: ASAuthorizationError.Code { .unknown }
    public static var canceled: ASAuthorizationError.Code { .canceled }
    public static var invalidResponse: ASAuthorizationError.Code { .invalidResponse }
    public static var notHandled: ASAuthorizationError.Code { .notHandled }
    public static var failed: ASAuthorizationError.Code { .failed }
}

// doc: https://developer.apple.com/documentation/authenticationservices/signinwithapplebutton — iOS 14.0
// (`@MainActor @preconcurrency struct SignInWithAppleButton`)
@MainActor @preconcurrency public struct SignInWithAppleButton: View {
    public var body: Never { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/signinwithapplebutton/init(_:onrequest:oncompletion:) — iOS 14.0
    nonisolated public init(_ label: SignInWithAppleButton.Label = .signIn, onRequest: @escaping (ASAuthorizationAppleIDRequest) -> Void,
                            onCompletion: @escaping (Result<ASAuthorization, any Error>) -> Void) {}
    // doc: https://developer.apple.com/documentation/authenticationservices/signinwithapplebutton/label — iOS 14.0
    public struct Label: Sendable {
        nonisolated public static var signIn: Label { fatalError() }
        nonisolated public static var `continue`: Label { fatalError() }
        nonisolated public static var signUp: Label { fatalError() }
    }
    // doc: https://developer.apple.com/documentation/authenticationservices/signinwithapplebutton/style — iOS 14.0
    public struct Style: Sendable {
        nonisolated public static var black: Style { fatalError() }
        nonisolated public static var white: Style { fatalError() }
        nonisolated public static var whiteOutline: Style { fatalError() }
    }
}
extension View {
    // doc: https://developer.apple.com/documentation/swiftui/view/signinwithapplebuttonstyle(_:) — iOS 14.0
    nonisolated public func signInWithAppleButtonStyle(_ style: SignInWithAppleButton.Style) -> some View { self }
}

// MARK: Web sign-in

open class ASWebAuthenticationSession: NSObject {
    // doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback — iOS 17.4
    open class Callback: NSObject, @unchecked Sendable {
        // doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback/customscheme(_:) — iOS 17.4
        open class func customScheme(_ customScheme: String) -> Self { fatalError() }
        // doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback/https(host:path:) — iOS 17.4
        open class func https(host: String, path: String) -> Self { fatalError() }
    }
}

// doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsessionerror — iOS 12.0
public struct ASWebAuthenticationSessionError: CustomNSError, Hashable, Error, Sendable {
    public static var errorDomain: String { fatalError() }
    public var code: ASWebAuthenticationSessionError.Code { fatalError() }
    // doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsessionerror/code — iOS 12.0
    public enum Code: Int, Hashable, Sendable {
        case canceledLogin = 1, presentationContextNotProvided, presentationContextInvalid
    }
    // doc: https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsessionerror/canceledlogin — iOS 12.0
    public static var canceledLogin: ASWebAuthenticationSessionError.Code { .canceledLogin }
}

// doc: https://developer.apple.com/documentation/authenticationservices/webauthenticationsession — iOS 16.4 (`@MainActor struct`)
@MainActor public struct WebAuthenticationSession: Sendable {
    // doc: https://developer.apple.com/documentation/authenticationservices/webauthenticationsession/browsersession — iOS 16.4
    public struct BrowserSession: Sendable {
        nonisolated public static var shared: BrowserSession { fatalError() }
        nonisolated public static var ephemeral: BrowserSession { fatalError() }
    }
    // doc: https://developer.apple.com/documentation/authenticationservices/webauthenticationsession/authenticate(using:callback:preferredbrowsersession:additionalheaderfields:) — iOS 17.4
    // (the `callbackURLScheme:` form is deprecated: not declared)
    @MainActor public func authenticate(using url: URL, callback: ASWebAuthenticationSession.Callback,
                                        preferredBrowserSession: WebAuthenticationSession.BrowserSession? = nil,
                                        additionalHeaderFields: [String: String]) async throws -> URL { fatalError() }
}
extension EnvironmentValues {
    // doc: https://developer.apple.com/documentation/swiftui/environmentvalues/webauthenticationsession — iOS 16.4
    public var webAuthenticationSession: WebAuthenticationSession { fatalError() }
}
