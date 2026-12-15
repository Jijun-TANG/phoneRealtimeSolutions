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
    ///
    /// `body` adds the announcements and the vibrations around it, and `screen` is the layout inside it. `isActive`
    /// comes from `MainTabs`: true while this tab is open and the app is not in the background. When it changes,
    /// SwiftUI cancels the task of the old value and starts one for the new value, so a running `activate` is told to
    /// stop before `deactivate` does its work. `onDisappear` calls `deactivate` too, for the case that the whole screen
    /// goes, as it does when the relay has ended the sign-in. A photo picked from the library also arrives here:
    /// `photoItem` is emptied, so that the same photo can be picked twice in a row, and `PhotoTaker.use` takes over.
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
    ///
    /// `CameraArea` with the picture, `results` with the cards and `AnswerControls` with the buttons share the place.
    /// `live` adds what starts and stops with the screen. `CameraArea` writes its size into `previewSize`, and `shoot`
    /// sends that size along with the tap, because the photo is cut to what was visible. The buttons get `shoot` and
    /// `switchTorch` as functions to call: the camera itself stays here, with the view that starts and stops it.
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
    ///
    /// `live` runs it as a task when this tab opens and when the app comes back to the front. The camera comes first:
    /// `CameraController.start` asks for the permission when it has to, and its answer decides what `CameraArea` shows
    /// and which buttons work. Then `AppModel.prepare` checks the relay with `GET /healthz`, opens a session with
    /// `POST /v1/sessions` if none is open, and from then on sends `POST /v1/warm` every 25 seconds. None of these
    /// waits blocks the screen. A question can even be sent while the relay is still being asked: `AppModel.run` then
    /// opens the session itself.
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
    ///
    /// The task of `live` calls it when `isActive` turns false, and `onDisappear` when the screen goes.
    /// `CameraController.stop` returns at once and does its work in the background, on a queue of its own.
    /// `AppModel.pause` ends the calls to `/v1/warm`. A question that is on its way is left alone: its task belongs to
    /// `AppModel` and goes on while another tab is open. A camera that was ready counts as starting again, so the photo
    /// button stays grey until the next `activate` has it running.
    private func deactivate() {
        UIApplication.shared.isIdleTimerDisabled = false
        camera.stop()  // also switches the light off
        model.pause()
        torchOn = false
        if cameraState == .ready { cameraState = .starting }  // no shutter before the camera is back
    }

    // MARK: Results

    /// The cards, newest first, under what stands in the way: no camera access, a relay that does not answer.
    ///
    /// `screen` places it right above `AnswerControls`. Each `AskCard` gets a function to call for "Try again": it
    /// notes the question in `retrying`, which opens `TryAgainSheet`, and Send in that sheet calls `AppModel.retry`.
    /// The sheet hangs on the whole list, because a single card can leave the list when it scrolls out of sight.
    /// SwiftUI draws the list again whenever `AppModel.asks` changes, so what `AppModel.apply` writes into an ask shows
    /// up on its card. The line about the relay comes and goes with `AppModel.status`.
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
    ///
    /// `results` hands it to SwiftUI's `sheet`, which keeps `TryAgainSheet` open as long as there is a question in it.
    /// It is a binding, a value that can be read and written. The tap on "Try again" in an `AskCard` fills `retrying`;
    /// when the user closes the sheet, SwiftUI writes nil here, and `retrying` is empty again.
    private var itemToRetry: Binding<AskItem?> {
        Binding(
            get: { @MainActor in model.asks.first { $0.id == retrying } },
            set: { @MainActor in retrying = $0?.id })
    }

    /// What to do about camera access that is off.
    ///
    /// `results` shows it above everything else once `activate` has learned from the camera that access is denied. The
    /// button leads to this app's page in iOS's Settings. When the user comes back, `activate` runs again and asks the
    /// camera anew, and the card is gone if access was given. Meanwhile the photo button is grey, and
    /// `AnswerControls.libraryButton` still works.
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
    ///
    /// `results` shows it in the place of the cards. The words change with the step: while a photo is under review,
    /// they point to the check mark. The first question that is sent puts a card on the list, and the hint goes; a new
    /// session empties the list and brings it back.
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
    ///
    /// `screen` hands it to `AnswerControls`, whose `shutterButton` calls it at each tap. It only gathers what the
    /// photo needs: the camera, its state, and the size of the picture on screen. `PhotoTaker.shoot` does the rest, and
    /// the photo reaches `AppModel.photoTaken` a moment later.
    private func shoot() {
        PhotoTaker(model: model).shoot(with: camera, in: cameraState, visible: previewSize)
    }

    /// The light button. Stays off when the camera refuses.
    ///
    /// `AnswerControls.torchButton` calls it. `CameraController.setTorch` answers whether the light is really on now,
    /// and `torchOn` keeps that answer, which is what the button shows. Nobody has to think of switching the light off:
    /// when the screen is left, `deactivate` stops the camera, and that puts the light out.
    private func switchTorch() {
        torchOn = camera.setTorch(!torchOn)
    }

    /// Decodes the last page taken, the one a review shows. Without pages there is no picture.
    ///
    /// `live` calls it when the screen appears, and each time the last page of `AppModel.capture` changes: a photo was
    /// taken, or the pages were sent or thrown away. The picture goes into `reviewImage`, and `CameraArea` shows it
    /// while a photo is under review.
    private func showLastPage() {
        reviewImage = model.capture.pages.last.flatMap { UIImage(data: $0) }
    }

    // MARK: When the answer lands

    /// The asks whose answer is there: a new one is announced to VoiceOver.
    ///
    /// VoiceOver is the screen reader of iOS. `body` watches this list, and an id that was not there before goes to
    /// `announceAnswer`. An id gets here when `AppModel.apply` has taken in the relay's `answer` event. Trying a
    /// question again takes its id off the list, because `AppModel.retry` starts with a fresh ask that has no answer
    /// yet, so the next answer is announced as well.
    private var answered: [UUID] {
        model.asks.filter { !$0.answers.isEmpty }.map(\.id)
    }

    /// Asks that offer to send their photos again: one more is announced to VoiceOver. One on its way again does not
    /// count, so that a second failure is announced too.
    ///
    /// `body` compares it with the number before, and has the sentence of `AskItem.photosMissingText` spoken when it
    /// has gone up. That happens with the last event of an ask, `done`, when the relay says that its photo store did
    /// not take every photo. On screen the same sentence stands on the card, in `AskCard.photosMissing`.
    private var photosMissingCount: Int {
        model.asks.filter { $0.photosMissing && !$0.isResending }.count
    }

    /// Answers that came inside their time limit: one more is the success haptic.
    ///
    /// A haptic is a short vibration of the phone. `body` gives this number to SwiftUI as its trigger: the phone
    /// vibrates when the number rises and "Haptics" is on in Settings. It rises with the answer itself, while the
    /// review of that question is still being written.
    private var inTimeCount: Int {
        model.asks.filter { !$0.answers.isEmpty && !$0.late }.count
    }

    /// Asks that failed or were answered late: one more is the error haptic.
    ///
    /// `body` watches it beside `inTimeCount`, with the same switch in Settings. A late answer is counted here and not
    /// there. An answer that came in time and whose review then broke off is felt twice: as a success first, and as an
    /// error afterwards.
    private var troubleCount: Int {
        model.asks.filter { Self.failed($0) || (!$0.answers.isEmpty && $0.late) }.count
    }

    /// Says whether an ask failed. The phase that is none of the three others carries the failure's sentence.
    ///
    /// `troubleCount` asks this of every question on the list. The phase is compared with the three others one by one
    /// because of a rule that `ViewContractTests` writes down: of all the screens, only the root view and `AskCard` may
    /// switch over an enum of `Core`.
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
    /// `body` calls it when a new id turns up in `answered`, so the answer is on its card already. `AskCard.spoken`
    /// writes the sentence, the same one that VoiceOver reads on that card. When "Speak answers" is on,
    /// `AppModel.apply` has given the answer to `Speaker.say` a moment before, and nothing more is said here.
    ///
    /// - Parameter id: `UUID`, its ask, which need not be the newest: an older one can have been tried again.
    private func announceAnswer(of id: UUID) {
        guard !model.settings.speakAnswers, let item = model.asks.first(where: { $0.id == id }) else { return }
        let spoken = AskCard.spoken(item) + (item.late ? ", late" : "")
        AccessibilityNotification.Announcement(spoken).post()
    }
}
