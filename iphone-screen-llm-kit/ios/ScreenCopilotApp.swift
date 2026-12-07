//  ScreenCopilotApp.swift — Screen Copilot (iOS 27+)
//
//  Minimal UI: relay URL + token, start/stop, spoken answers and a short log.
//  Answers are spoken (AirPods or speaker) because iOS has no overlay over other
//  apps, and notification banners can be suppressed while the screen is shared.

import AVFoundation
import SwiftUI

@main
struct ScreenCopilotApp: App {
    @State private var model = CopilotModel()

    var body: some Scene {
        WindowGroup { ContentView(model: model) }
    }
}

// MARK: - Model

@MainActor
@Observable
final class CopilotModel {
    var status = "Idle"
    var isStreaming = false
    var framesSent = 0
    var speakAnswers = true
    var answers: [String] = []

    @ObservationIgnored private var streamer: ScreenStreamer?
    @ObservationIgnored private var generation = UUID()
    private let speaker = Speaker()  // a `let`, so Observation ignores it

    func start(server: String, token: String, fps: Double) {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(), scheme == "wss" || scheme == "ws" else {
            status = "Server URL must look like wss://host/ws"
            return
        }
        let generation = UUID()  // ignore late events from a previous session
        self.generation = generation
        let streamer = ScreenStreamer { [weak self] event in
            guard let self else { return }
            Task { @MainActor in self.handle(event, generation: generation) }
        }
        self.streamer = streamer
        isStreaming = true
        framesSent = 0
        streamer.start(StreamerConfig(url: url, token: token, fps: fps))
    }

    func stop() {
        streamer?.stop()
    }

    private func handle(_ event: StreamerEvent, generation: UUID) {
        guard generation == self.generation else { return }
        switch event {
        case .status(let text), .error(let text):
            status = text
        case .framesSent(let count):
            framesSent = count
        case .skipped:
            break
        case .answer(let text, let latencyMs):
            answers.insert(latencyMs.map { "\(text)  · \($0) ms" } ?? text, at: 0)
            answers = Array(answers.prefix(30))
            if speakAnswers { speaker.say(text) }
        case .stopped:
            streamer?.deactivatePicker()
            streamer = nil
            isStreaming = false
        }
    }
}

// MARK: - Speech

/// Speaks answers and ducks other audio only while talking. `.duckOthers` makes
/// the session mixable, which is what allows starting speech from the background.
@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func say(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .word) }  // newest answer wins
        synthesizer.speak(AVSpeechUtterance(string: text))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseAudioIfIdle() }
    }

    private func releaseAudioIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - UI

struct ContentView: View {
    @Bindable var model: CopilotModel
    @AppStorage("serverURL") private var serverURL = "wss://your-relay.example.com/ws"
    @AppStorage("relayToken") private var token = ""
    @AppStorage("maxFPS") private var fps = 2.0

    var body: some View {
        NavigationStack {
            Form {
                Section("Relay") {
                    TextField("wss://…/ws", text: $serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(model.isStreaming)
                    SecureField("Token", text: $token)
                        .disabled(model.isStreaming)
                    Stepper("Max \(fps, specifier: "%.1f") frames/s", value: $fps, in: 0.5...4, step: 0.5)
                        .disabled(model.isStreaming)
                    Toggle("Speak answers", isOn: $model.speakAnswers)
                }

                Section {
                    Button(model.isStreaming ? "Stop" : "Start screen copilot",
                           role: model.isStreaming ? .destructive : nil) {
                        if model.isStreaming {
                            model.stop()
                        } else {
                            model.start(server: serverURL, token: token, fps: fps)
                        }
                    }
                    LabeledContent("Status", value: model.status)
                    LabeledContent("Frames sent", value: "\(model.framesSent)")
                } footer: {
                    Text("Choose “Entire Screen”, then switch to any app. Nothing is sent while the screen doesn’t change.")
                }

                if !model.answers.isEmpty {
                    Section("Answers") {
                        ForEach(Array(model.answers.enumerated()), id: \.offset) { _, answer in
                            Text(answer)
                        }
                    }
                }
            }
            .navigationTitle("Screen Copilot")
        }
    }
}
