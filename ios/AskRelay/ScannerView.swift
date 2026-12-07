//  ScannerView.swift — camera, one Ask button, countdown, answer and review cards.

import PhotosUI
import SwiftUI

struct ScannerView: View {
    @Bindable var model: AppModel
    @State private var camera = CameraController()
    @State private var hasCamera = false
    @State private var previewSize = CGSize.zero
    @State private var photoItem: PhotosPickerItem?
    @State private var showSettings = false

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                cameraArea
                    .frame(height: geometry.size.height * 0.4)
                results
                controls
            }
        }
        .background(Color(.systemBackground))
        .sheet(isPresented: $showSettings) { SettingsView(model: model) }
        .task {
            UIApplication.shared.isIdleTimerDisabled = true  // the screen must not lock mid-question
            hasCamera = await camera.start()
            await model.prepare()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
            model.pause()
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            askWithPhoto(item)
        }
    }

    // MARK: Camera

    private var cameraArea: some View {
        ZStack(alignment: .top) {
            Group {
                if hasCamera {
                    CameraPreview(session: camera.session)
                } else {
                    DemoQuestionView()  // no camera (simulator): a built-in question stands in for the scene
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { previewSize = $0 }
            topBar
        }
        .clipped()
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if let relay = model.activeRelay {
                Label {
                    Text(relay.name).lineLimit(1)
                } icon: {
                    Image(systemName: relay.kind == "mac" ? "desktopcomputer" : "ipad")
                }
                Circle().fill(statusColor).frame(width: 9, height: 9)
                    .accessibilityLabel(statusLabel)
            }
            Spacer()
            Button { showSettings = true } label: {
                Image(systemName: "gearshape.fill").padding(6)
            }
            .accessibilityLabel("Settings")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(10)
    }

    private var statusColor: Color {
        switch model.status {
        case .online: .green
        case .offline: .red
        case .unknown: .gray
        }
    }

    private var statusLabel: String {
        switch model.status {
        case .online(let ms): "Relay online, \(ms) milliseconds"
        case .offline: "Relay unreachable"
        case .unknown: "Relay not checked yet"
        }
    }

    // MARK: Results

    private var results: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if let banner = model.banner {
                    Label(banner, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.status == .offline {
                    Label("The relay doesn't answer. Check that it runs and that both devices share a network.",
                          systemImage: "wifi.slash")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.asks.isEmpty {
                    Text(hasCamera ? "Point at a question and tap Ask." : "No camera here. Tap Ask to send the demo question, or pick a photo.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                }
                ForEach(model.asks) { item in
                    AskCard(item: item) { model.retry(item.id) }
                }
            }
            .padding(12)
        }
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("Seconds to answer", selection: $model.deadline) {
                ForEach(model.deadlines, id: \.self) { Text("\($0) s").tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Image(systemName: "photo.on.rectangle").font(.title2).frame(width: 56, height: 56)
                }
                .accessibilityLabel("Ask with a photo from the library")
                Spacer()
                Button(action: askWithCamera) {
                    ZStack {
                        Circle().fill(model.isAsking ? Color.gray : Color.accentColor).frame(width: 84, height: 84)
                        Circle().stroke(.background, lineWidth: 3).frame(width: 72, height: 72)
                        Text("Ask").font(.title3.bold()).foregroundStyle(.white)
                    }
                }
                .disabled(model.isAsking || model.activeRelay == nil)
                .accessibilityLabel("Ask")
                Spacer()
                Color.clear.frame(width: 56, height: 56)
            }
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
        .background(.bar)
    }

    // MARK: Asking

    private func askWithCamera() {
        let tapped = ContinuousClock.now
        guard model.beginAsk() else { return }
        let edge = CGFloat(model.maxLongEdge)
        guard hasCamera else {  // simulator: render the demo question as the "photo"
            let renderer = ImageRenderer(content: DemoQuestionView().frame(width: 390, height: 300))
            renderer.scale = 3
            if let image = renderer.uiImage, let jpeg = jpegForUpload(image, maxLongEdge: edge) {
                model.ask(jpegs: [jpeg], tapped: tapped)
            } else {
                model.cancelAsk("The demo question could not be rendered.")
            }
            return
        }
        let aspect: CGFloat? = previewSize.height > 0 ? previewSize.width / previewSize.height : nil
        let camera = camera
        Task {
            let jpeg = await Task.detached(priority: .userInitiated) {
                camera.snapshotJPEG(maxLongEdge: edge, quality: 0.7, visibleAspect: aspect)
            }.value
            if let jpeg {
                model.ask(jpegs: [jpeg], tapped: tapped)
            } else {
                model.cancelAsk("The camera has no picture yet. Try again.")
            }
        }
    }

    private func askWithPhoto(_ item: PhotosPickerItem) {
        let tapped = ContinuousClock.now
        guard model.beginAsk() else { return }
        let edge = CGFloat(model.maxLongEdge)
        Task {
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
               let jpeg = jpegForUpload(image, maxLongEdge: edge) {
                model.ask(jpegs: [jpeg], tapped: tapped)
            } else {
                model.cancelAsk("That photo could not be read.")
            }
        }
    }
}

// MARK: - Cards

struct AskCard: View {
    let item: AskItem
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch item.phase {
            case .waiting:
                CountdownView(startedAt: item.startedAt, deadline: item.deadline)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                if !item.jpegs.isEmpty {
                    Button("Try again", action: retry).buttonStyle(.bordered)
                }
            case .answered, .done:
                answer
            }
            ForEach(item.questions) { QuestionReview(question: $0) }
            if item.phase == .answered {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Writing the review…").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(item.issues, id: \.self) { issue in
                if item.phase == .done || item.phase == .answered {
                    Label(issue, systemImage: "eye.trianglebadge.exclamationmark").font(.subheadline).foregroundStyle(.orange)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.answers.map(\.answer).joined(separator: " · "))
                    .font(.system(size: 56, weight: .heavy, design: .rounded))
                    .minimumScaleFactor(0.35).lineLimit(2)
                    .accessibilityLabel("Answer: " + item.answers.map(\.answer).joined(separator: ", "))
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if let clientMs = item.clientMs {
                        Text(Self.seconds(clientMs)).font(.title2.monospacedDigit().bold())
                    }
                    Text(item.late ? "late" : "of \(item.deadline) s")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(item.late ? .red : .secondary)
                }
            }
            if let clientMs = item.clientMs, let ttfaMs = item.ttfaMs {
                // The relay's time to the answer is almost all model time. The rest is capture, network, screen.
                Text("Model \(Self.precise(ttfaMs)) · everything else \(Self.precise(max(0, clientMs - ttfaMs)))"
                     + (item.model.map { " · \($0)" } ?? ""))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    static func seconds(_ ms: Int) -> String {
        String(format: "%.1f s", Double(ms) / 1000)
    }

    /// Milliseconds below one second, so a small overhead stays visible.
    static func precise(_ ms: Int) -> String {
        ms < 1000 ? "\(ms) ms" : seconds(ms)
    }
}

struct QuestionReview: View {
    let question: Question

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.questionText).font(.headline)
            if question.kind == "mcq" {
                ForEach(question.choices, id: \.self) { choice in
                    let correct = choice.label == question.answer
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(choice.label).font(.body.bold()).frame(minWidth: 18, alignment: .leading)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(choice.text).fontWeight(correct ? .semibold : .regular)
                            if !correct, !choice.keyError.isEmpty {  // a wrong choice: just the key error
                                Text(choice.keyError).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        if correct {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Correct")
                        }
                    }
                }
            } else if !question.answerText.isEmpty {
                Label(question.answerText, systemImage: "pencil.line").font(.body.weight(.semibold))
            }
            if !question.explanation.isEmpty {
                Text(question.explanation).font(.subheadline).foregroundStyle(.secondary)
            }
            if question.confidence < 0.6 {
                Label("Low confidence: check this", systemImage: "questionmark.circle.fill")
                    .font(.subheadline).foregroundStyle(.orange)
            }
        }
        .padding(.top, 4)
    }
}

struct CountdownView: View {
    let startedAt: Date
    let deadline: Int

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
            ring(left: max(0, Double(deadline) - context.date.timeIntervalSince(startedAt)))
        }
    }

    private func ring(left: Double) -> some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color(.tertiarySystemFill), lineWidth: 7)
                Circle().trim(from: 0, to: left / Double(deadline))
                    .stroke(left > 0 ? Color.accentColor : Color.red, style: StrokeStyle(lineWidth: 7, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text(String(format: "%.0f", left.rounded(.up)))
                    .font(.title2.monospacedDigit().bold())
            }
            .frame(width: 64, height: 64)
            Text(left > 0 ? "Thinking…" : "Time's up. Still waiting for the answer.")
                .font(.headline).foregroundStyle(left > 0 ? Color.primary : Color.red)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The scene the simulator "photographs": a QCM question, the kind the app is built for.
struct DemoQuestionView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Question 7").font(.caption.weight(.semibold)).foregroundStyle(.gray)
            Text("Quelle est la capitale de l'Australie ?").font(.title3.weight(.semibold))
            ForEach(["A.  Sydney", "B.  Canberra", "C.  Melbourne", "D.  Perth"], id: \.self) {
                Text($0).font(.body)
            }
        }
        .foregroundStyle(.black)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .background(Color.white)
    }
}
