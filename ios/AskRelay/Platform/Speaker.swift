//  Speaker.swift — speaks answers and ducks other audio only while talking.
//  From iphone-screen-llm-kit (ScreenCopilotApp.swift), with a language hint added.

import AVFoundation

/// Speaks answers aloud, over other sound.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()

    /// Listens to the synthesizer, to know when it has finished.
    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speaks a text at once. One still being spoken is cut off.
    ///
    /// - Parameters:
    ///   - text: `String`.
    ///   - language: `String?`, such as "fr-FR", nil for the voice of the phone's language.
    func say(_ text: String, language: String? = nil) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }  // the newest answer wins
        let utterance = AVSpeechUtterance(string: text)
        if let language, let voice = AVSpeechSynthesisVoice(language: language) { utterance.voice = voice }
        synthesizer.speak(utterance)
    }

    /// A text was spoken to its end: the sound of other apps may come back. May be called off the main actor.
    ///
    /// - Parameters:
    ///   - synthesizer: `AVSpeechSynthesizer`, not used.
    ///   - utterance: `AVSpeechUtterance`, not used.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    /// A text was cut off, by a newer one as a rule. May be called off the main actor.
    ///
    /// - Parameters:
    ///   - synthesizer: `AVSpeechSynthesizer`, not used.
    ///   - utterance: `AVSpeechUtterance`, not used.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    /// Gives other apps their volume back, unless the next text is already being spoken.
    private func releaseAudioIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
