//  AnswerView.swift — answer mode: the live camera, the answer cards, and one row of four buttons of
//  one size: library, photo, check mark, light. The photo button takes the photo; then, unless the
//  setting "Confirm before sending" is off, the check mark sends it to the relay. The camera is above
//  the cards, or beside them when the phone is on its side. The time limit is in Settings.

import Accessibility
import PhotosUI
import SwiftUI
import UIKit

struct AnswerView: View {
    @Bindable var model: AppModel
    /// False while another tab is on screen or the app is in the background: no camera, no warm-up.
    let isActive: Bool

    @State private var camera = CameraController()
    @State private var cameraState = CameraState.starting
    @State private var hasTorch = false
    @State private var torchOn = false
    @State private var previewSize = CGSize.zero
    @State private var photoItem: PhotosPickerItem?
    /// The photo under review, decoded once per page and not on every redraw.
    @State private var reviewImage: UIImage?
    @Environment(\.openURL) private var openURL

    var body: some View {
        live
            .onChange(of: answeredCount) { old, new in
                if new > old { announceAnswer() }
            }
            .sensoryFeedback(trigger: model.capture.shots) { _, _ in model.settings.haptics ? .impact : nil }
            .sensoryFeedback(trigger: inTimeCount) { old, new in
                model.settings.haptics && new > old ? .success : nil
            }
            .sensoryFeedback(trigger: troubleCount) { old, new in
                model.settings.haptics && new > old ? .error : nil
            }
    }

    /// The screen with its lifecycle: what starts and stops with `isActive`, and the photo picker.
    private var live: some View {
        screen
            .task(id: isActive) {
                if isActive {
                    await activate()
                } else {
                    deactivate()
                }
            }
            .onDisappear { deactivate() }
            .onAppear { showLastPage() }
            .onChange(of: model.capture.pages.last) { showLastPage() }
            .onChange(of: photoItem) { _, item in
                guard let item else { return }
                photoItem = nil
                usePhoto(item)
            }
    }

    private var screen: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let onItsSide = size.width > size.height
            // One layout that changes, not two screens: the live picture survives the turn.
            let layout = onItsSide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                cameraArea
                    .frame(width: size.width * (onItsSide ? 0.55 : 1), height: size.height * (onItsSide ? 1 : 0.4))
                VStack(spacing: 0) {
                    results
                    // The buttons keep their full height and the cards, which scroll, give way: a stack
                    // otherwise shares what is left equally, and text cut to fit is how it would show.
                    controls
                        .layoutPriority(1)
                }
            }
        }
        .background(Color(uiColor: .systemBackground))
    }

    // MARK: Lifecycle

    private func activate() async {
        UIApplication.shared.isIdleTimerDisabled = true  // the screen must not lock mid-question
        let state = await camera.start()
        if Task.isCancelled { return }  // left meanwhile: deactivate() has run, and the camera obeys the last call
        cameraState = state
        hasTorch = state == .ready && CameraController.hasTorch
        await model.prepare()
        if Task.isCancelled { model.pause() }  // left while the relay was being asked: no warm-up off screen
    }

    private func deactivate() {
        UIApplication.shared.isIdleTimerDisabled = false
        camera.stop()  // also switches the light off
        model.pause()
        torchOn = false
        if cameraState == .ready { cameraState = .starting }  // no shutter before the camera is back
    }

    // MARK: Camera

    private var cameraArea: some View {
        ZStack(alignment: .top) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            topBar
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { previewSize = $0 }
        .overlay(alignment: .bottom) { pageCaption }
        .clipped()
        // Black beside the notch too, when the phone is on its side. Not under the tab bar: its labels would vanish.
        .background(Color.black, ignoresSafeAreaEdges: .horizontal)
    }

    @ViewBuilder private var picture: some View {
        if model.capture.phase == .reviewing, let reviewImage {
            Image(uiImage: reviewImage)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("The photo you took")
        } else if cameraState == .ready {
            CameraPreview(camera: camera)
                .accessibilityLabel("Camera")
        } else if cameraState == .noCamera {
            DemoQuestionView()  // no camera (simulator): a built-in question stands in for the scene
        } else if cameraState == .denied {
            Image(systemName: "video.slash.fill")
                .font(.largeTitle)
                .foregroundStyle(.white)
                .accessibilityHidden(true)  // the words are in the card below
        } else {
            ProgressView()
                .tint(.white)
                .accessibilityLabel("Starting the camera")
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            if let relay = model.activeRelay {
                Label {
                    Text(relay.name).lineLimit(1)
                } icon: {
                    Image(systemName: relay.kind == "mac" ? "desktopcomputer" : "ipad")
                }
                StatusDot(model: model)
                Text(model.status.text)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)  // the dot's label says it
            }
            Spacer()
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(10)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)  // one line over the picture, at every text size
    }

    /// "Page 2 of 4": which page of the question the picture is, once there is more than one.
    @ViewBuilder private var pageCaption: some View {
        if let page = pageNumber {
            Text("Page \(page) of \(CaptureFlow.maxPages)")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .padding(8)
        }
    }

    /// The number of the page on screen (under review) or about to be taken; nil for a one-page question.
    private var pageNumber: Int? {
        let kept = model.capture.pages.count
        if model.capture.phase == .reviewing { return kept > 1 ? kept : nil }
        return kept > 0 ? kept + 1 : nil
    }

    // MARK: Results

    private var results: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                if cameraState == .denied { cameraDenied }
                if model.status == .offline {
                    Label("The relay doesn't answer. Check that it runs and that both devices share a network.",
                          systemImage: "wifi.slash")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.asks.isEmpty {
                    Text(hint)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.top, 24)
                }
                ForEach(model.asks) { item in
                    AskCard(item: item) { model.retry(item.id) }
                }
            }
            .padding(12)
        }
    }

    private var cameraDenied: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Camera access is off", systemImage: "video.slash.fill").font(.headline)
            Text("Allow the camera for AskRelay in Settings, or choose a photo from the library.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    /// The next button to tap, in words, while no question has been asked yet: the buttons have none.
    private var hint: String {
        if model.capture.phase == .reviewing {
            return "Tap the check mark to send the photo."
        }
        if cameraState == .noCamera {
            return "No camera here. Tap the camera button to use the demo question, or choose a photo."
        }
        return "Point at a question and tap the camera button."
    }

    // MARK: Controls

    private var controls: some View {
        VStack(spacing: 10) {
            if let caption {
                Text(caption)
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }
            pagesBar
            buttonRow
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
        // Up to the first accessibility size the stacked buttons fit under the camera on the smallest
        // iPhone; beyond it they would not, and a button cut off the screen cannot be tapped.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// One line above the buttons: why a button is disabled, or what the shutter does.
    private var caption: String? {
        if model.capture.phase == .reviewing {
            if model.isAsking { return "Waiting for the previous answer…" }
            return model.capture.canAddPage ? nil : "A question can have \(CaptureFlow.maxPages) pages at most."
        }
        if model.settings.confirmBeforeSending { return nil }
        return model.isAsking ? "Waiting for the previous answer…" : "Photos are sent as soon as they are taken."
    }

    private var shutterLabel: String {
        model.settings.confirmBeforeSending ? "Take photo" : "Take photo and send"
    }

    /// The shutter and the library are live while the camera aims; with photos sent at once, only
    /// while no answer is pending (one request at a time).
    private var canShoot: Bool {
        guard model.capture.phase == .aiming else { return false }
        return model.settings.confirmBeforeSending || !model.isAsking
    }

    /// The simulator has no camera and "photographs" the demo question: the shutter works there too.
    private var cameraWorks: Bool {
        cameraState == .ready || cameraState == .noCamera
    }

    /// Always the same four, in the same places: one that has nothing to do now is grey, none moves.
    private var buttonRow: some View {
        HStack(spacing: 0) {
            Group {
                libraryButton
                shutterButton
                sendButton
                torchButton
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: 420)  // an iPad is wide: the four stay together
    }

    private var libraryButton: some View {
        // The label closure of PhotosPicker cannot read the view's state: constants only.
        PhotosPicker(selection: $photoItem, matching: .images) {
            Label("Choose a photo from the library", systemImage: "photo.on.rectangle")
        }
        .buttonStyle(RoundButtonStyle())
        .disabled(!canShoot)
    }

    private var shutterButton: some View {
        Button(shutterLabel, systemImage: "camera.fill", action: shoot)
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(!canShoot || !cameraWorks)
    }

    /// The check mark: the photo is good, it goes to the relay.
    private var sendButton: some View {
        Button(model.sendLabel, systemImage: "checkmark") { model.sendPages() }
            .buttonStyle(RoundButtonStyle(isNextStep: true))
            .disabled(model.capture.phase != .reviewing || model.isAsking)
    }

    private var torchButton: some View {
        Button(torchOn ? "Turn the light off" : "Turn the light on",
               systemImage: torchOn ? "flashlight.on.fill" : "flashlight.off.fill") {
            torchOn = camera.setTorch(!torchOn)
        }
        .buttonStyle(RoundButtonStyle())
        .disabled(!hasTorch)
    }

    /// Above the row, only while there are pages: with a photo on screen, take it again or add one;
    /// while the camera aims for one more page, the way back to those already taken.
    @ViewBuilder private var pagesBar: some View {
        if model.capture.phase == .reviewing {
            sideBySide {
                Button("Retake") { model.retakePage() }
                Button("Add page") { model.addPage() }
                    .disabled(!model.capture.canAddPage)
            }
        } else if !model.capture.pages.isEmpty {
            sideBySide {
                Button("Back to the photos taken") { model.reviewPages() }
                    .disabled(model.capture.phase != .aiming)
                Button("Discard all", role: .destructive) { model.discardPages() }
            }
        }
    }

    /// Two buttons in one row when both labels fit, else stacked (large text): no label is ever cut.
    private func sideBySide(@ViewBuilder _ buttons: () -> some View) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { buttons() }
            VStack(spacing: 8) { buttons() }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)  // targets of 44 points or more
    }

    // MARK: Taking the photo

    /// The shutter. The model says whether a photo may be taken now; the photo then goes back to it,
    /// and the model shows it for review or sends it at once, as the setting says.
    private func shoot() {
        guard cameraWorks, model.shutter() else { return }
        let edge = CGFloat(model.settings.maxLongEdge)
        guard cameraState == .ready else {  // simulator: render the demo question as the "photo"
            let renderer = ImageRenderer(content: DemoQuestionView().frame(width: 390, height: 300))
            renderer.scale = 3
            if let image = renderer.uiImage, let jpeg = jpegForUpload(image, maxLongEdge: edge) {
                model.photoTaken(jpeg)
            } else {
                model.photoFailed(.unreadablePhoto)
            }
            return
        }
        let aspect: CGFloat? = previewSize.height > 0 ? previewSize.width / previewSize.height : nil
        let camera = camera
        Task {
            // Scaling and JPEG-encoding the newest frame takes tens of milliseconds: not on the main actor.
            let jpeg = await Task.detached(priority: .userInitiated) {
                camera.snapshotJPEG(maxLongEdge: edge, quality: 0.7, visibleAspect: aspect)
            }.value
            if let jpeg {
                model.photoTaken(jpeg)
            } else {
                model.photoFailed()  // the camera has no picture yet
            }
        }
    }

    /// A photo from the library takes the same path as a photo taken: review, or sent at once.
    private func usePhoto(_ item: PhotosPickerItem) {
        guard model.shutter() else { return }
        let edge = CGFloat(model.settings.maxLongEdge)
        Task {
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
               let jpeg = jpegForUpload(image, maxLongEdge: edge) {
                model.photoTaken(jpeg)
            } else {
                model.photoFailed(.unreadablePhoto)
            }
        }
    }

    private func showLastPage() {
        reviewImage = model.capture.pages.last.flatMap { UIImage(data: $0) }
    }

    // MARK: When the answer lands

    private var answeredCount: Int {
        model.asks.filter { !$0.answers.isEmpty }.count
    }

    /// Answers that came inside their time limit: one more is the success haptic.
    private var inTimeCount: Int {
        model.asks.filter { !$0.answers.isEmpty && !$0.late }.count
    }

    /// Asks that failed or were answered late: one more is the error haptic.
    private var troubleCount: Int {
        model.asks.filter { Self.failed($0) || (!$0.answers.isEmpty && $0.late) }.count
    }

    /// The phase that is none of the three others carries the failure's sentence.
    private static func failed(_ item: AskItem) -> Bool {
        item.phase != .waiting && item.phase != .answered && item.phase != .done
    }

    /// For someone who looks at the paper, not the phone, with VoiceOver on. Not when the app
    /// already speaks the answers itself.
    private func announceAnswer() {
        guard !model.settings.speakAnswers, let item = model.asks.first(where: { !$0.answers.isEmpty }) else { return }
        let spoken = AskCard.spoken(item) + (item.late ? ", late" : "")
        AccessibilityNotification.Announcement(spoken).post()
    }
}

/// The four buttons under the camera: a symbol in a circle, all of one size. VoiceOver reads the title.
private struct RoundButtonStyle: ButtonStyle {
    /// Filled while it can be tapped: the photo, then the check mark.
    var isNextStep = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let filled = isNextStep && isEnabled
        configuration.label
            .labelStyle(.iconOnly)
            .font(.title2)
            .foregroundStyle(filled ? Color.white : isEnabled ? Color.accentColor : Color.secondary)
            .frame(width: 56, height: 56)
            .background(filled ? Color.accentColor : Color(uiColor: .secondarySystemFill), in: Circle())
            .opacity(isEnabled && !configuration.isPressed ? 1 : 0.5)
    }
}
