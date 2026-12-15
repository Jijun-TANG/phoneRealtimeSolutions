//  Speaker.swift — speaks answers and ducks other audio only while talking.
//  From iphone-screen-llm-kit (ScreenCopilotApp.swift), with a language hint added.

import AVFoundation

/// Speaks answers aloud, over other sound.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()

    /// Listens to the synthesizer, to know when it has finished.
    ///
    /// `AppEnvironment.live` makes the one speaker of the app at its start, on the main actor, the thread that draws
    /// the screen. No other app is turned down before `say` is called. From here on the system reports the end of each
    /// text to the two `speechSynthesizer` functions.
    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speaks a text at once. One still being spoken is cut off.
    ///
    /// `AppModel.apply` reaches this through `AppEnvironment.speak` when the first answer of an ask arrives and the
    /// setting "Speak answers" is on. The card shows the answer at the same moment, usually while the model is still
    /// writing the review. The call returns at once, and the voice goes on beside everything else. When the voice has
    /// finished, `releaseAudioIfIdle` gives other apps their sound back. No caller names a language so far, so the
    /// voice is always that of the phone's language.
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
    /// `say` has returned long before the system calls this, perhaps on another thread. The synthesizer belongs to the
    /// main actor, so the work goes into a task that runs there. A new answer can arrive in that short moment, which is
    /// why `releaseAudioIfIdle` looks once more before it does anything.
    ///
    /// - Parameters:
    ///   - synthesizer: `AVSpeechSynthesizer`, not used.
    ///   - utterance: `AVSpeechUtterance`, not used.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    /// A text was cut off, by a newer one as a rule. May be called off the main actor.
    ///
    /// This follows from `say` itself, which stops the voice when a newer answer arrives. The task made here gets its
    /// turn on the main actor only after `say` has ended, and by then the new text has begun. `releaseAudioIfIdle`
    /// therefore finds the voice busy as a rule and leaves other apps turned down. When the new text is over, the other
    /// `speechSynthesizer` brings their sound back.
    ///
    /// - Parameters:
    ///   - synthesizer: `AVSpeechSynthesizer`, not used.
    ///   - utterance: `AVSpeechUtterance`, not used.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    /// Gives other apps their volume back, unless the next text is already being spoken.
    ///
    /// Both `speechSynthesizer` functions end here, in a task on the main actor. `say` has turned other apps down
    /// before, and this is the only place that undoes it. `say` runs on the main actor too, so no new text can begin
    /// between the check and the release.
    private func releaseAudioIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
