//  CaptureFlowTests.swift — every arrow of the diagram in CaptureFlow.swift: what each step does,
//  what it asks the caller to do, and when the deadline clock starts.

import Foundation
import Testing

@testable import AskRelay

/// The capture flow alone: no camera, no network, and the time of each tap given as a value.
struct CaptureFlowTests {
    private let first = Data([0xFF, 0xD8, 0x01]), second = Data([0xFF, 0xD8, 0x02]), third = Data([0xFF, 0xD8, 0x03])
    private let tap = ContinuousClock.now
    /// Seven seconds after `tap`: a photo looked at before Send.
    ///
    /// The tests hand it to `CaptureFlow.send` or to a second tap on the shutter, so that the result shows which of the
    /// two moments the flow has kept. Nobody waits for those seconds: the time is only a value here.
    private var later: ContinuousClock.Instant { tap + .seconds(7) }

    /// A flow in review with these pages, each taken with "Confirm before sending" on.
    ///
    /// The tests of Send, Retake and Add page begin with this, because a review can only be reached through earlier
    /// steps. It walks there itself: `shutter`, then `photo`, and `addPage` before each further page. So the flow is
    /// one that the buttons could have made, and not a state put together by hand.
    ///
    /// - Parameter pages: `[Data]`, in the order taken, at least one.
    /// - Returns: `CaptureFlow`.
    private func reviewing(_ pages: [Data]) -> CaptureFlow {
        var flow = CaptureFlow()
        for (index, page) in pages.enumerated() {
            if index > 0 { _ = flow.addPage() }
            _ = flow.shutter(confirm: true, at: tap)
            _ = flow.photo(page)
        }
        return flow
    }

    /// Ready for a first photo, with the page limit the relays have too.
    ///
    /// `AppModel` starts with such a value in `capture`, and `AnswerView` shows the live camera for it. The limit of
    /// pages is written in the app and again in each relay, and this test pins the app's number down.
    @Test func aNewFlowAimsWithNoPages() {
        let flow = CaptureFlow()
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 0 && flow.canAddPage)
        #expect(CaptureFlow.maxPages == 4)  // the relays' limit (MAX_IMAGES_PER_ASK)
    }

    // MARK: aiming → capturing

    /// The flow takes no picture itself: it tells the caller to, and ignores a second tap meanwhile.
    ///
    /// On the phone `AppModel.shutter` takes this step, and when the answer is yes `PhotoTaker` fetches the newest
    /// frame of the camera in the background. That takes a moment, and a second tap in that time must not start a
    /// second photo.
    @Test func theShutterAsksForAPhoto() {
        var flow = CaptureFlow()
        #expect(flow.shutter(confirm: true, at: tap) == .capture)
        #expect(flow.phase == .capturing && flow.pages.isEmpty)
        #expect(flow.shutter(confirm: true, at: later) == .none)  // one photo at a time
        #expect(flow.phase == .capturing)
    }

    // MARK: capturing → reviewing | send | notice

    /// The "confirm ON" arrow of the diagram.
    ///
    /// `AppModel.photoTaken` gives the picture to `photo` and does what comes back: with `none` there is nothing to
    /// send. The picture waits in `pages`, and `AnswerView` shows the last one of them for review. `shots` has gone up
    /// by one, which is the signal for the haptic, the short vibration of the shutter.
    @Test func withConfirmationThePhotoIsShownAndNothingIsSent() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: true, at: tap)
        #expect(flow.photo(first) == .none)
        #expect(flow.phase == .reviewing && flow.pages == [first] && flow.shots == 1)
    }

    /// The "confirm OFF" arrow: the wait for the camera counts against the deadline.
    ///
    /// The choice is made at the tap and kept with it until the picture arrives. `photo` then returns `send` with the
    /// page and the moment of the tap, and `AppModel.perform` makes an ask of that. The flow is empty again in the same
    /// step, so the camera is free while the ask is under way.
    @Test func withoutConfirmationThePhotoIsSentAtOnceAndTheClockStartedAtTheTap() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: false, at: tap)
        #expect(flow.photo(first) == .send(pages: [first], tapped: tap))
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 1)
    }

    /// A camera without a picture yet costs a notice and nothing else.
    ///
    /// When the camera has no picture to give, `PhotoTaker` calls `AppModel.photoFailed`, and that takes this step. The
    /// notice that comes back goes on the banner. `shots` stays where it is, so the phone gives no haptic for a photo
    /// that was never taken.
    @Test func noFrameGoesBackToTheCameraWithTheReason() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: true, at: tap)
        #expect(flow.captureFailed() == .notice(.noFrame))
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 0)
        #expect(flow.shutter(confirm: true, at: tap) == .capture)  // and the shutter works again
    }

    /// A second page that fails leads back to the review of the first, not to an empty camera.
    ///
    /// `reviewing` supplies the first page, and `addPage` opens the camera for one more. This failure is the one of the
    /// photo library, a picture that cannot be read, and the flow hands the reason back as it got it. The page that was
    /// there must still be there.
    @Test func noFrameWithKeptPagesGoesBackToThem() {
        var flow = reviewing([first])
        _ = flow.addPage()
        _ = flow.shutter(confirm: true, at: tap)
        #expect(flow.captureFailed(.unreadablePhoto) == .notice(.unreadablePhoto))
        #expect(flow.phase == .reviewing && flow.pages == [first])
    }

    // MARK: reviewing → send | retake | add page

    /// The time spent looking at the photo is not charged to the ask.
    ///
    /// The picture was taken at `tap` and is sent at `later`, and the effect must carry the second of the two.
    /// `AppModel.sendPages` hands it on to `AppModel.ask`, where the countdown starts from it. A second tap on Send
    /// finds the flow aiming again and gets nothing.
    @Test func sendSendsThePagesAndTheClockStartsAtSend() {
        var flow = reviewing([first])
        #expect(flow.send(at: later) == .send(pages: [first], tapped: later))  // not the shutter tap
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
        #expect(flow.send(at: later) == .none)  // nothing is sent twice
    }

    /// With one page the flow starts over; with two, only the last one goes.
    ///
    /// `AppModel.retakePage`, the button Retake, takes this step and needs no answer from it. The picture on screen is
    /// always the last one in `pages`, so dropping the last one drops what the user sees. Both times the camera is live
    /// again afterwards.
    @Test func retakeDropsThePhotoOnScreen() {
        var one = reviewing([first])
        one.retake()
        #expect(one.phase == .aiming && one.pages.isEmpty)

        var two = reviewing([first, second])
        two.retake()
        #expect(two.phase == .aiming && two.pages == [first])  // the earlier page is kept
    }

    /// Two pages become one ask, in the order taken.
    ///
    /// `addPage` only opens the camera, and the page itself comes through `shutter` and `photo` like the first one. The
    /// order matters beyond this flow: `multipartBody` writes the pages into the request in the same order, as
    /// page1.jpg, page2.jpg and so on.
    @Test func addPageGoesBackToTheCameraAndKeepsThePages() {
        var flow = reviewing([first])
        #expect(flow.addPage() == .none)
        #expect(flow.phase == .aiming && flow.pages == [first])
        _ = flow.shutter(confirm: true, at: tap)
        _ = flow.photo(second)
        #expect(flow.phase == .reviewing && flow.pages == [first, second])
        #expect(flow.send(at: later) == .send(pages: [first, second], tapped: later))
    }

    /// A fifth page is refused at Add page, the only way to one, and a retake makes room again.
    ///
    /// The test fills an ask and then tries both ways to one page more, Add page and the shutter. `AnswerControls`
    /// greys the button out by the same `canAddPage`, so the notice is for a call that comes all the same. After a
    /// retake there is room again, and the ask that goes out has four pages.
    @Test func anAskHasAtMostFourPages() {
        var flow = reviewing([first, second, third])
        #expect(flow.canAddPage && flow.addPage() == .none)
        _ = flow.shutter(confirm: true, at: tap)
        _ = flow.photo(first)
        #expect(flow.pages.count == 4 && !flow.canAddPage)
        #expect(flow.addPage() == .notice(.pageLimit))
        #expect(flow.phase == .reviewing && flow.pages.count == 4)  // still on the fourth photo
        #expect(flow.shutter(confirm: true, at: tap) == .none)  // and no way to a fifth
        flow.retake()
        #expect(flow.pages.count == 3 && flow.canAddPage)
        _ = flow.shutter(confirm: true, at: tap)
        _ = flow.photo(second)
        #expect(flow.send(at: later) == .send(pages: [first, second, third, second], tapped: later))
    }

    /// The setting is read at the shutter tap, and the pages already taken belong to the same question.
    ///
    /// Somebody takes a page, taps Add page, switches the setting off in the Settings tab and comes back. The first
    /// page still waits in the flow, so the next picture must not leave without it: `photo` returns both as one ask.
    /// Its clock starts at the second tap on the shutter.
    @Test func switchingConfirmationOffSendsTheKeptPagesWithTheNextPhoto() {
        var flow = reviewing([first])
        _ = flow.addPage()
        _ = flow.shutter(confirm: false, at: later)
        #expect(flow.photo(second) == .send(pages: [first, second], tapped: later))
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
    }

    // MARK: review, discard

    /// The way back to the photos without taking another; with none there is no review.
    ///
    /// After a retake the flow aims with one page left, and then `AnswerControls` offers the button "Back to the photos
    /// taken". `AppModel.reviewPages` takes this step for it. On an empty flow the same call must do nothing, or the
    /// screen would show a review without a picture.
    @Test func reviewGoesBackToTheKeptPages() {
        var flow = reviewing([first, second])
        flow.retake()
        flow.review()
        #expect(flow.phase == .reviewing && flow.pages == [first])

        var empty = CaptureFlow()
        empty.review()
        #expect(empty.phase == .aiming)  // nothing to look at
    }

    /// From the review, and with a photo still on its way.
    ///
    /// `AppModel.discardPages` calls `discard` for the button Discard all, and `AppModel.resetSession` does when
    /// another session or relay begins. The camera may be at work on a picture at that moment, and nobody can call it
    /// back. So `photo` and `captureFailed` must ignore what arrives after a discard, and the second half of the test
    /// plays just that.
    @Test func discardForgetsThePagesFromAnyStep() {
        var flow = reviewing([first, second])
        flow.discard()
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
        #expect(flow.shots == 2)  // the haptic trigger never goes down

        var capturing = CaptureFlow()
        _ = capturing.shutter(confirm: false, at: tap)
        capturing.discard()
        // The photo that was on its way arrives: it is dropped, not sent.
        #expect(capturing.photo(first) == .none)
        #expect(capturing.captureFailed() == .none)
        #expect(capturing.phase == .aiming && capturing.pages.isEmpty && capturing.shots == 0)
    }

    // MARK: Steps that do not apply

    /// Each step tried in the phases where the diagram has no arrow for it: the whole value stays equal.
    ///
    /// On the screen the buttons of such steps are grey or not there, but a photo that is on its way can still arrive
    /// at any moment. `CaptureFlow` is the only guard, as `AppModel` hands every call on to it. The test keeps a copy
    /// of the flow and compares the whole value, so a page or a tap that was touched would show too.
    @Test func aStepThatDoesNotApplyChangesNothing() {
        var aiming = CaptureFlow()
        #expect(aiming.photo(first) == .none && aiming.captureFailed() == .none)
        #expect(aiming.send(at: tap) == .none && aiming.addPage() == .none)
        aiming.retake()
        #expect(aiming == CaptureFlow())

        var capturing = CaptureFlow()
        _ = capturing.shutter(confirm: true, at: tap)
        let before = capturing
        #expect(capturing.send(at: later) == .none && capturing.addPage() == .none)
        capturing.retake()
        capturing.review()
        #expect(capturing == before)

        var inReview = reviewing([first])
        let shown = inReview
        #expect(inReview.shutter(confirm: true, at: later) == .none)  // Add page comes first
        #expect(inReview.photo(second) == .none && inReview.captureFailed() == .none)
        inReview.review()
        #expect(inReview == shown)
    }

    /// The count triggers the shutter's haptic: a photo moves it, a failure does not.
    ///
    /// `AnswerView` watches `shots` and gives the haptic of the shutter whenever it changes. The photos are sent at
    /// once here, so `pages` is empty again after each of them, and the count has to go on all the same.
    @Test func shotsCountsEveryPhotoTaken() {
        var flow = CaptureFlow()
        for expected in 1...3 {
            _ = flow.shutter(confirm: false, at: tap)
            _ = flow.photo(first)
            #expect(flow.shots == expected)
        }
        _ = flow.shutter(confirm: true, at: tap)
        _ = flow.captureFailed()
        #expect(flow.shots == 3)  // no photo, no count
    }

    /// Whatever the order of the taps, an ask has 1 to 4 pages, a review has something to show, and what was sent
    /// is gone.
    ///
    /// 300 walks of 60 steps from a fixed seed: a failure comes back at the next run.
    ///
    /// The other tests follow the arrows of the diagram one by one; this one takes them in orders nobody has thought
    /// of. Its inner function `next` chooses at each step which method of `CaptureFlow` is called, and the rules are
    /// checked after every single step. The number of sends at the end guards the test itself: walks that never send
    /// would prove little.
    @Test func theRulesHoldForAnyOrderOfSteps() {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        /// The next number of a small linear congruential generator.
        ///
        /// Each step of a walk calls this for the setting and for the step to take, and sometimes once more to choose
        /// between `discard` and `review`. Every call moves `seed` on, so the same numbers come in the same order at
        /// every run. With the random numbers of the system a failure could not be repeated.
        ///
        /// - Parameter bound: `UInt64`, the first number that is too large.
        /// - Returns: `UInt64`, from 0 up to, not including, `bound`.
        func next(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (seed >> 33) % bound
        }
        var sends = 0
        for _ in 0..<300 {
            var flow = CaptureFlow()
            var shots = 0
            for step in 0..<60 {
                let confirm = next(2) == 0
                var effect = CaptureFlow.Effect.none
                switch next(9) {
                case 0, 1: effect = flow.shutter(confirm: confirm, at: tap)
                case 2, 3: effect = flow.photo(Data([UInt8(step)]))
                case 4: effect = flow.captureFailed()
                case 5: effect = flow.send(at: later)
                case 6: effect = flow.addPage()
                case 7: flow.retake()
                default: next(5) == 0 ? flow.discard() : flow.review()
                }
                if case .send(let pages, _) = effect {
                    sends += 1
                    #expect((1...CaptureFlow.maxPages).contains(pages.count))
                    #expect(flow.phase == .aiming && flow.pages.isEmpty)
                }
                #expect(flow.pages.count <= CaptureFlow.maxPages)
                #expect(flow.phase != .reviewing || !flow.pages.isEmpty)
                #expect(flow.shots >= shots)
                shots = flow.shots
            }
        }
        #expect(sends > 100)  // the walk really sends
    }
}
