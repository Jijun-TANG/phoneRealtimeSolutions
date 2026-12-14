//  AnswerView.swift — answer mode: the live camera, the answer cards, and the controls. The photo button
//  takes the photo; then, unless the setting "Confirm before sending" is off, the check mark sends it to
//  the relay. The camera is above the cards, or beside them when the phone is on its side. The time limit
//  is in Settings. This file holds the layout, what starts and stops with the screen, and the cards.

import Accessibility
import PhotosUI
import SwiftUI
import UIKit

/// The Answer tab.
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
    /// The failed question whose Try again is open.
    @State private var retrying: UUID?

    var body: some View {
        live
            .onChange(of: answered) { old, new in
                if let id = new.first(where: { !old.contains($0) }) { announceAnswer(of: id) }
            }
            .onChange(of: model.queue) { old, new in
                if new.count > old.count, let place = new.last.flatMap(model.placeInLine) {
                    AccessibilityNotification.Announcement(place).post()
                }
            }
            .onChange(of: photosMissingCount) { old, new in
                if new > old { AccessibilityNotification.Announcement(AskItem.photosMissingText).post() }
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
                PhotoTaker(model: model).use(item)
            }
    }

    /// The layout: the picture, then the cards and the controls under it or beside it.
    private var screen: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let onItsSide = size.width > size.height
            // One layout that changes, not two screens: the live picture survives the turn.
            let layout = onItsSide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                CameraArea(
                    model: model, camera: camera, state: cameraState, reviewImage: reviewImage, size: $previewSize
                )
                .frame(width: size.width * (onItsSide ? 0.55 : 1), height: size.height * (onItsSide ? 1 : 0.4))
                VStack(spacing: 0) {
                    results
                    // The buttons keep their full height and the cards, which scroll, give way: a stack
                    // otherwise shares what is left equally, and text cut to fit is how it would show.
                    AnswerControls(
                        model: model, shutterWorks: cameraState.shutterWorks, hasTorch: hasTorch, torchOn: torchOn,
                        photoItem: $photoItem, shoot: shoot, switchTorch: switchTorch
                    )
                    .layoutPriority(1)
                }
            }
        }
        .ignoresSafeArea(.keyboard)  // it belongs to the sheet of Try again: nothing here moves for it
        .background(Theme.paper)
    }

    // MARK: Lifecycle

    /// Keeps the screen on, starts the camera and gets the relay ready, so that the first question pays for none of it.
    ///
    /// Cancelled when the screen is left. It looks for that after each wait, so as not to undo what `deactivate()` did.
    private func activate() async {
        UIApplication.shared.isIdleTimerDisabled = true  // the screen must not lock mid-question
        let state = await camera.start()
        if Task.isCancelled { return }  // left meanwhile: deactivate() decides, and the camera obeys the last call
        cameraState = state
        hasTorch = state == .ready && CameraController.hasTorch
        await model.prepare()
        if Task.isCancelled { model.pause() }  // left while the relay was being asked: no warm-up off screen
    }

    /// Undoes `activate()`: the screen may lock, the camera rests, the relay is no longer kept warm. Calling it twice
    /// does no harm.
    private func deactivate() {
        UIApplication.shared.isIdleTimerDisabled = false
        camera.stop()  // also switches the light off
        model.pause()
        torchOn = false
        if cameraState == .ready { cameraState = .starting }  // no shutter before the camera is back
    }

    // MARK: Results

    /// The cards, newest first, under what stands in the way: no camera access, a relay that does not answer.
    private var results: some View {
        ScrollView {
            LazyVStack(spacing: Theme.Space.m) {
                if cameraState == .denied { cameraDenied }
                if model.status == .offline {
                    Label(
                        "The relay doesn't answer. Check that it runs and that both devices share a network.",
                        systemImage: "wifi.slash"
                    )
                    .font(.subheadline).foregroundStyle(Theme.soft)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.asks.isEmpty {
                    Text(hint)
                        .font(.subheadline).foregroundStyle(Theme.soft)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity).padding(.top, Theme.Space.xl)
                }
                ForEach(model.asks) { item in
                    AskCard(model: model, item: item) { retrying = item.id }
                }
            }
            .padding(Theme.Space.m)
        }
        .sheet(item: itemToRetry) { item in
            TryAgainSheet(words: item.words) { model.retry(item.id, words: $0) }
        }
    }

    /// The question whose Try again is open, as it is now. None once it has left the list (another relay, a new
    /// session): the sheet then closes by itself.
    private var itemToRetry: Binding<AskItem?> {
        Binding(
            get: { @MainActor in model.asks.first { $0.id == retrying } },
            set: { @MainActor in retrying = $0?.id })
    }

    /// What to do about camera access that is off.
    private var cameraDenied: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Label("Camera access is off", systemImage: "video.slash.fill").font(.headline).foregroundStyle(Theme.ink)
            Text("Allow the camera for AskRelay in Settings, or choose a photo from the library.")
                .font(.subheadline).foregroundStyle(Theme.soft)
            OpenSettingsButton()
                .buttonStyle(SheetButtonStyle())
        }
        .padding(Theme.Space.l)
        .card()
    }

    /// The next button to tap, while no question has been asked yet: the buttons themselves carry no words.
    private var hint: String {
        if model.capture.phase == .reviewing {
            return "Tap the check mark to send the photo."
        }
        if cameraState == .noCamera {
            return "No camera here. Tap the camera button to use the demo question, or choose a photo."
        }
        return "Point at a question and tap the camera button."
    }

    // MARK: Photo and light

    /// The photo button: the model gets the photo, or the reason there is none.
    private func shoot() {
        PhotoTaker(model: model).shoot(with: camera, in: cameraState, visible: previewSize)
    }

    /// The light button. Stays off when the camera refuses.
    private func switchTorch() {
        torchOn = camera.setTorch(!torchOn)
    }

    /// Decodes the last page taken, the one a review shows. Without pages there is no picture.
    private func showLastPage() {
        reviewImage = model.capture.pages.last.flatMap { UIImage(data: $0) }
    }

    // MARK: When the answer lands

    /// The asks whose answer is there: a new one is announced to VoiceOver.
    private var answered: [UUID] {
        model.asks.filter { !$0.answers.isEmpty }.map(\.id)
    }

    /// Asks that offer to send their photos again: one more is announced to VoiceOver. One on its way again does not
    /// count, so that a second failure is announced too.
    private var photosMissingCount: Int {
        model.asks.filter { $0.photosMissing && !$0.isResending }.count
    }

    /// Answers that came inside their time limit: one more is the success haptic.
    private var inTimeCount: Int {
        model.asks.filter { !$0.answers.isEmpty && !$0.late }.count
    }

    /// Asks that failed or were answered late: one more is the error haptic.
    private var troubleCount: Int {
        model.asks.filter { Self.failed($0) || (!$0.answers.isEmpty && $0.late) }.count
    }

    /// Says whether an ask failed. The phase that is none of the three others carries the failure's sentence.
    ///
    /// - Parameter item: `AskItem`.
    /// - Returns: `Bool`.
    private static func failed(_ item: AskItem) -> Bool {
        item.phase != .waiting && item.phase != .answered && item.phase != .done
    }

    /// Has VoiceOver say an answer that has just come.
    ///
    /// For someone who looks at the paper, not the phone, with VoiceOver on. Not when the app already speaks the
    /// answers itself.
    ///
    /// - Parameter id: `UUID`, its ask, which need not be the newest: an older one can have been tried again.
    private func announceAnswer(of id: UUID) {
        guard !model.settings.speakAnswers, let item = model.asks.first(where: { $0.id == id }) else { return }
        let spoken = AskCard.spoken(item) + (item.late ? ", late" : "")
        AccessibilityNotification.Announcement(spoken).post()
    }
}
