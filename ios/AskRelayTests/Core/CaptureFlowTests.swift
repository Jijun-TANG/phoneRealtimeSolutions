//  CaptureFlowTests.swift — every arrow of the diagram in CaptureFlow.swift: what each step does,
//  what it asks the caller to do, and when the deadline clock starts.

import Foundation
import Testing
@testable import AskRelay

struct CaptureFlowTests {
    private let first = Data([0xFF, 0xD8, 0x01]), second = Data([0xFF, 0xD8, 0x02]), third = Data([0xFF, 0xD8, 0x03])
    private let tap = ContinuousClock.now
    private var later: ContinuousClock.Instant { tap + .seconds(7) }

    /// A flow in review with these pages, each taken with "Confirm before sending" on.
    private func reviewing(_ pages: [Data]) -> CaptureFlow {
        var flow = CaptureFlow()
        for (index, page) in pages.enumerated() {
            if index > 0 { _ = flow.addPage() }
            _ = flow.shutter(confirm: true, busy: false, at: tap)
            _ = flow.photo(page, busy: false)
        }
        return flow
    }

    @Test func aNewFlowAimsWithNoPages() {
        let flow = CaptureFlow()
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 0 && flow.canAddPage)
        #expect(CaptureFlow.maxPages == 4)  // the relay's limit (MAX_IMAGES)
    }

    // MARK: aiming → capturing

    @Test func theShutterAsksForAPhoto() {
        var flow = CaptureFlow()
        #expect(flow.shutter(confirm: true, busy: false, at: tap) == .capture)
        #expect(flow.phase == .capturing && flow.pages.isEmpty)
        #expect(flow.shutter(confirm: true, busy: false, at: later) == .none)  // one photo at a time
        #expect(flow.phase == .capturing)
    }

    @Test func withoutConfirmationTheShutterWaitsForTheAnswerOfTheLastAsk() {
        // The photo would be sent the moment it is taken, and only one ask runs at a time.
        var flow = CaptureFlow()
        #expect(flow.shutter(confirm: false, busy: true, at: tap) == .none)
        #expect(flow.phase == .aiming)
        #expect(flow.shutter(confirm: false, busy: false, at: tap) == .capture)
    }

    @Test func withConfirmationAPhotoCanBeTakenWhileAnAskStillRuns() {
        var flow = CaptureFlow()
        #expect(flow.shutter(confirm: true, busy: true, at: tap) == .capture)
        #expect(flow.photo(first, busy: true) == .none)
        #expect(flow.phase == .reviewing && flow.pages == [first])
    }

    // MARK: capturing → reviewing | send | notice

    @Test func withConfirmationThePhotoIsShownAndNothingIsSent() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        #expect(flow.photo(first, busy: false) == .none)
        #expect(flow.phase == .reviewing && flow.pages == [first] && flow.shots == 1)
    }

    @Test func withoutConfirmationThePhotoIsSentAtOnceAndTheClockStartedAtTheTap() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: false, busy: false, at: tap)
        #expect(flow.photo(first, busy: false) == .send(pages: [first], tapped: tap))
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 1)
    }

    @Test func aPhotoWhoseSlotWasTakenSinceTheTapWaitsInReview() {
        // Confirmation is off, the shutter was free, and a retry started before the photo arrived.
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: false, busy: false, at: tap)
        #expect(flow.photo(first, busy: true) == .none)
        #expect(flow.phase == .reviewing && flow.pages == [first])
        #expect(flow.send(busy: false, at: later) == .send(pages: [first], tapped: later))
    }

    @Test func noFrameGoesBackToTheCameraWithTheReason() {
        var flow = CaptureFlow()
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        #expect(flow.captureFailed() == .notice(.noFrame))
        #expect(flow.phase == .aiming && flow.pages.isEmpty && flow.shots == 0)
        #expect(flow.shutter(confirm: true, busy: false, at: tap) == .capture)  // and the shutter works again
    }

    @Test func noFrameWithKeptPagesGoesBackToThem() {
        var flow = reviewing([first])
        _ = flow.addPage()
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        #expect(flow.captureFailed(.unreadablePhoto) == .notice(.unreadablePhoto))
        #expect(flow.phase == .reviewing && flow.pages == [first])
    }

    // MARK: reviewing → send | retake | add page

    @Test func sendSendsThePagesAndTheClockStartsAtSend() {
        var flow = reviewing([first])
        #expect(flow.send(busy: false, at: later) == .send(pages: [first], tapped: later))  // not the shutter tap
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
        #expect(flow.send(busy: false, at: later) == .none)  // nothing is sent twice
    }

    @Test func sendWaitsWhileAnAskStillRuns() {
        var flow = reviewing([first])
        #expect(flow.send(busy: true, at: later) == .none)
        #expect(flow.phase == .reviewing && flow.pages == [first])  // the photo is not lost
        #expect(flow.send(busy: false, at: later) == .send(pages: [first], tapped: later))
    }

    @Test func retakeDropsThePhotoOnScreen() {
        var one = reviewing([first])
        one.retake()
        #expect(one.phase == .aiming && one.pages.isEmpty)

        var two = reviewing([first, second])
        two.retake()
        #expect(two.phase == .aiming && two.pages == [first])  // the earlier page is kept
    }

    @Test func addPageGoesBackToTheCameraAndKeepsThePages() {
        var flow = reviewing([first])
        #expect(flow.addPage() == .none)
        #expect(flow.phase == .aiming && flow.pages == [first])
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        _ = flow.photo(second, busy: false)
        #expect(flow.phase == .reviewing && flow.pages == [first, second])
        #expect(flow.send(busy: false, at: later) == .send(pages: [first, second], tapped: later))  // one ask, in the order taken
    }

    @Test func anAskHasAtMostFourPages() {
        var flow = reviewing([first, second, third])
        #expect(flow.canAddPage && flow.addPage() == .none)
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        _ = flow.photo(first, busy: false)
        #expect(flow.pages.count == 4 && !flow.canAddPage)
        #expect(flow.addPage() == .notice(.pageLimit))
        #expect(flow.phase == .reviewing && flow.pages.count == 4)  // still on the fourth photo
        #expect(flow.shutter(confirm: true, busy: false, at: tap) == .none)  // and no way to a fifth
        flow.retake()
        #expect(flow.pages.count == 3 && flow.canAddPage)
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        _ = flow.photo(second, busy: false)
        #expect(flow.send(busy: false, at: later) == .send(pages: [first, second, third, second], tapped: later))
    }

    @Test func switchingConfirmationOffSendsTheKeptPagesWithTheNextPhoto() {
        var flow = reviewing([first])
        _ = flow.addPage()
        _ = flow.shutter(confirm: false, busy: false, at: later)
        #expect(flow.photo(second, busy: false) == .send(pages: [first, second], tapped: later))
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
    }

    // MARK: review, discard

    @Test func reviewGoesBackToTheKeptPages() {
        var flow = reviewing([first, second])
        flow.retake()
        flow.review()
        #expect(flow.phase == .reviewing && flow.pages == [first])

        var empty = CaptureFlow()
        empty.review()
        #expect(empty.phase == .aiming)  // nothing to look at
    }

    @Test func discardForgetsThePagesFromAnyStep() {
        var flow = reviewing([first, second])
        flow.discard()
        #expect(flow.phase == .aiming && flow.pages.isEmpty)
        #expect(flow.shots == 2)  // the haptic trigger never goes down

        var capturing = CaptureFlow()
        _ = capturing.shutter(confirm: false, busy: false, at: tap)
        capturing.discard()
        // The photo that was on its way arrives: it is dropped, not sent.
        #expect(capturing.photo(first, busy: false) == .none)
        #expect(capturing.captureFailed() == .none)
        #expect(capturing.phase == .aiming && capturing.pages.isEmpty && capturing.shots == 0)
    }

    // MARK: Steps that do not apply

    @Test func aStepThatDoesNotApplyChangesNothing() {
        var aiming = CaptureFlow()
        #expect(aiming.photo(first, busy: false) == .none && aiming.captureFailed() == .none)
        #expect(aiming.send(busy: false, at: tap) == .none && aiming.addPage() == .none)
        aiming.retake()
        #expect(aiming == CaptureFlow())

        var capturing = CaptureFlow()
        _ = capturing.shutter(confirm: true, busy: false, at: tap)
        let before = capturing
        #expect(capturing.send(busy: false, at: later) == .none && capturing.addPage() == .none)
        capturing.retake()
        capturing.review()
        #expect(capturing == before)

        var inReview = reviewing([first])
        let shown = inReview
        #expect(inReview.shutter(confirm: true, busy: false, at: later) == .none)  // Add page comes first
        #expect(inReview.photo(second, busy: false) == .none && inReview.captureFailed() == .none)
        inReview.review()
        #expect(inReview == shown)
    }

    @Test func shotsCountsEveryPhotoTaken() {
        var flow = CaptureFlow()
        for expected in 1...3 {
            _ = flow.shutter(confirm: false, busy: false, at: tap)
            _ = flow.photo(first, busy: false)
            #expect(flow.shots == expected)
        }
        _ = flow.shutter(confirm: true, busy: false, at: tap)
        _ = flow.captureFailed()
        #expect(flow.shots == 3)  // no photo, no count
    }

    /// Whatever the order of the taps, an ask has 1 to 4 pages, a review has something to show, and
    /// what was sent is gone.
    @Test func theRulesHoldForAnyOrderOfSteps() {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: UInt64) -> UInt64 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (seed >> 33) % bound
        }
        var sends = 0
        for _ in 0..<300 {
            var flow = CaptureFlow()
            var shots = 0
            for step in 0..<60 {
                let confirm = next(2) == 0, busy = next(4) == 0
                var effect = CaptureFlow.Effect.none
                switch next(9) {
                case 0, 1: effect = flow.shutter(confirm: confirm, busy: busy, at: tap)
                case 2, 3: effect = flow.photo(Data([UInt8(step)]), busy: busy)
                case 4: effect = flow.captureFailed()
                case 5: effect = flow.send(busy: busy, at: later)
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
