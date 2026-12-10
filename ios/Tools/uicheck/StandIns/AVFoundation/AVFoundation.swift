//  AVFoundation.swift — camera capture (Platform/Camera.swift) and speech (Platform/Speaker.swift).
//  Old API (iOS 4–10), from memory unless a line cites the documentation. Capture classes are NOT Sendable
//  and NOT main-actor (as documented): the app's camera controller guards them with its own queue.
@_exported import AppleFoundation
@_exported import QuartzCore
@_exported import CoreImage  // for CVPixelBuffer (CoreVideo in the SDK, which AVFoundation re-exports)

// MARK: Capture

public struct AVMediaType: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static var video: AVMediaType { fatalError() }
    public static var audio: AVMediaType { fatalError() }
}
public enum AVAuthorizationStatus: Int, Sendable { case notDetermined, restricted, denied, authorized }

// doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice — iOS 4.0
open class AVCaptureDevice: NSObject {
    public struct DeviceType: RawRepresentable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static var builtInWideAngleCamera: DeviceType { fatalError() }
        public static var builtInUltraWideCamera: DeviceType { fatalError() }
        public static var builtInTelephotoCamera: DeviceType { fatalError() }
    }
    public enum Position: Int, Sendable { case unspecified, back, front }
    public enum FocusMode: Int, Sendable { case locked, autoFocus, continuousAutoFocus }
    public enum AutoFocusRangeRestriction: Int, Sendable { case none, near, far }
    public enum TorchMode: Int, Sendable { case off, on, auto }

    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/default(_:for:position:) — iOS 10.0
    open class func `default`(_ deviceType: AVCaptureDevice.DeviceType, for mediaType: AVMediaType?, position: AVCaptureDevice.Position) -> AVCaptureDevice? { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/requestaccess(for:completionhandler:) — iOS 7.0 (its async form)
    open class func requestAccess(for mediaType: AVMediaType) async -> Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/authorizationstatus(for:) — iOS 7.0
    open class func authorizationStatus(for mediaType: AVMediaType) -> AVAuthorizationStatus { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/lockforconfiguration() — iOS 4.0
    open func lockForConfiguration() throws {}
    open func unlockForConfiguration() {}
    open func isFocusModeSupported(_ focusMode: AVCaptureDevice.FocusMode) -> Bool { fatalError() }
    open var focusMode: AVCaptureDevice.FocusMode { get { fatalError() } set {} }
    open var isAutoFocusRangeRestrictionSupported: Bool { fatalError() }
    open var autoFocusRangeRestriction: AVCaptureDevice.AutoFocusRangeRestriction { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/hastorch — iOS 4.0
    open var hasTorch: Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/istorchavailable — iOS 5.0
    open var isTorchAvailable: Bool { fatalError() }
    open var isTorchActive: Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedevice/torchmode-swift.property — iOS 4.0
    open var torchMode: AVCaptureDevice.TorchMode { get { fatalError() } set {} }
    open func isTorchModeSupported(_ torchMode: AVCaptureDevice.TorchMode) -> Bool { fatalError() }
    open func setTorchModeOn(level torchLevel: Float) throws {}
}

open class AVCaptureInput: NSObject {}
open class AVCaptureDeviceInput: AVCaptureInput {
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturedeviceinput/init(device:) — iOS 4.0
    public init(device: AVCaptureDevice) throws {}
    open var device: AVCaptureDevice { fatalError() }
}
open class AVCaptureOutput: NSObject {
    open func connection(with mediaType: AVMediaType) -> AVCaptureConnection? { fatalError() }
}
// doc: https://developer.apple.com/documentation/avfoundation/avcaptureconnection — iOS 4.0
open class AVCaptureConnection: NSObject {
    // doc: https://developer.apple.com/documentation/avfoundation/avcaptureconnection/isvideorotationanglesupported(_:) — iOS 17.0
    open func isVideoRotationAngleSupported(_ videoRotationAngle: CGFloat) -> Bool { fatalError() }
    // doc: https://developer.apple.com/documentation/avfoundation/avcaptureconnection/videorotationangle — iOS 17.0
    open var videoRotationAngle: CGFloat { get { fatalError() } set {} }
    open var isEnabled: Bool { get { fatalError() } set {} }
}

public final class CMSampleBuffer: @unchecked Sendable {}
public func CMSampleBufferGetImageBuffer(_ sbuf: CMSampleBuffer) -> CVImageBuffer? { fatalError() }

public protocol AVCaptureVideoDataOutputSampleBufferDelegate: NSObjectProtocol {
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutputsamplebufferdelegate/captureoutput(_:didoutput:from:) — iOS 4.0 (optional)
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection)
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection)
}
extension AVCaptureVideoDataOutputSampleBufferDelegate {
    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {}
    public func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {}
}
// doc: https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput — iOS 4.0
open class AVCaptureVideoDataOutput: AVCaptureOutput {
    public override init() {}
    open var alwaysDiscardsLateVideoFrames: Bool { get { fatalError() } set {} }
    open var videoSettings: [String: Any]! { get { fatalError() } set {} }
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturevideodataoutput/setsamplebufferdelegate(_:queue:) — iOS 4.0
    open func setSampleBufferDelegate(_ sampleBufferDelegate: (any AVCaptureVideoDataOutputSampleBufferDelegate)?, queue sampleBufferCallbackQueue: DispatchQueue?) {}
}

// doc: https://developer.apple.com/documentation/avfoundation/avcapturesession — iOS 4.0
open class AVCaptureSession: NSObject {
    public struct Preset: RawRepresentable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static var photo: Preset { fatalError() }
        public static var high: Preset { fatalError() }
        public static var medium: Preset { fatalError() }
        public static var hd1280x720: Preset { fatalError() }
        public static var hd1920x1080: Preset { fatalError() }
        public static var hd4K3840x2160: Preset { fatalError() }
    }
    public override init() {}
    open var inputs: [AVCaptureInput] { fatalError() }
    open var outputs: [AVCaptureOutput] { fatalError() }
    open var isRunning: Bool { fatalError() }
    open var sessionPreset: AVCaptureSession.Preset { get { fatalError() } set {} }
    open func canSetSessionPreset(_ preset: AVCaptureSession.Preset) -> Bool { fatalError() }
    open func canAddInput(_ input: AVCaptureInput) -> Bool { fatalError() }
    open func addInput(_ input: AVCaptureInput) {}
    open func removeInput(_ input: AVCaptureInput) {}
    open func canAddOutput(_ output: AVCaptureOutput) -> Bool { fatalError() }
    open func addOutput(_ output: AVCaptureOutput) {}
    open func beginConfiguration() {}
    open func commitConfiguration() {}
    // doc: https://developer.apple.com/documentation/avfoundation/avcapturesession/startrunning() — iOS 4.0
    open func startRunning() {}
    open func stopRunning() {}
}

public struct AVLayerVideoGravity: RawRepresentable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static var resize: AVLayerVideoGravity { fatalError() }
    public static var resizeAspect: AVLayerVideoGravity { fatalError() }
    public static var resizeAspectFill: AVLayerVideoGravity { fatalError() }
}
// doc: https://developer.apple.com/documentation/avfoundation/avcapturevideopreviewlayer — iOS 4.0
open class AVCaptureVideoPreviewLayer: CALayer, @unchecked Sendable {
    open var session: AVCaptureSession? { get { fatalError() } set {} }
    open var videoGravity: AVLayerVideoGravity { get { fatalError() } set {} }
    open var connection: AVCaptureConnection? { fatalError() }
}

// MARK: Audio session and speech

// doc: https://developer.apple.com/documentation/avfaudio/avaudiosession — iOS 3.0 (Sendable)
open class AVAudioSession: NSObject, @unchecked Sendable {
    public struct Category: RawRepresentable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static var ambient: Category { fatalError() }
        public static var soloAmbient: Category { fatalError() }
        public static var playback: Category { fatalError() }
        public static var record: Category { fatalError() }
        public static var playAndRecord: Category { fatalError() }
    }
    public struct Mode: RawRepresentable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static var `default`: Mode { fatalError() }
        public static var spokenAudio: Mode { fatalError() }
        public static var voicePrompt: Mode { fatalError() }
    }
    public struct CategoryOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let mixWithOthers = CategoryOptions(rawValue: 1)
        public static let duckOthers = CategoryOptions(rawValue: 2)
        public static let interruptSpokenAudioAndMixWithOthers = CategoryOptions(rawValue: 17)
    }
    public struct SetActiveOptions: OptionSet, Sendable {
        public let rawValue: UInt
        public init(rawValue: UInt) { self.rawValue = rawValue }
        public static let notifyOthersOnDeactivation = SetActiveOptions(rawValue: 1)
    }
    open class func sharedInstance() -> AVAudioSession { fatalError() }
    // doc: https://developer.apple.com/documentation/avfaudio/avaudiosession/setcategory(_:mode:options:) — iOS 10.0
    open func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions = []) throws {}
    // doc: https://developer.apple.com/documentation/avfaudio/avaudiosession/setactive(_:options:) — iOS 6.0
    open func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions = []) throws {}
}

public enum AVSpeechBoundary: Int, Sendable { case immediate, word }
open class AVSpeechSynthesisVoice: NSObject {
    // doc: https://developer.apple.com/documentation/avfaudio/avspeechsynthesisvoice/init(language:) — iOS 7.0
    public init?(language languageCode: String?) {}
    open var language: String { fatalError() }
}
// doc: https://developer.apple.com/documentation/avfaudio/avspeechutterance — iOS 7.0
open class AVSpeechUtterance: NSObject {
    public init(string: String) {}
    open var voice: AVSpeechSynthesisVoice? { get { fatalError() } set {} }
    open var rate: Float { get { fatalError() } set {} }
    open var volume: Float { get { fatalError() } set {} }
    open var pitchMultiplier: Float { get { fatalError() } set {} }
}
// doc: https://developer.apple.com/documentation/avfaudio/avspeechsynthesizerdelegate (`protocol AVSpeechSynthesizerDelegate : NSObjectProtocol, Sendable`)
public protocol AVSpeechSynthesizerDelegate: NSObjectProtocol, Sendable {
    // doc: https://developer.apple.com/documentation/avfaudio/avspeechsynthesizerdelegate/speechsynthesizer(_:didfinish:) — iOS 7.0 (optional)
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance)
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance)
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance)
}
extension AVSpeechSynthesizerDelegate {
    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {}
    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {}
    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {}
}
// doc: https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer — iOS 7.0
open class AVSpeechSynthesizer: NSObject {
    public override init() {}
    open var delegate: (any AVSpeechSynthesizerDelegate)? { get { fatalError() } set {} }
    open var isSpeaking: Bool { fatalError() }
    open var isPaused: Bool { fatalError() }
    open func speak(_ utterance: AVSpeechUtterance) {}
    // doc: https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/stopspeaking(at:) — iOS 7.0
    @discardableResult open func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { fatalError() }
}
