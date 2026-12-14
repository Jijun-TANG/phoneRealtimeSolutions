//  CaptureFlow.swift — answer mode's steps as a value: take the photo, look at it, send it.
//  Every step is a method that says what the caller must do now. The camera, the settings and
//  the network stay outside, so every arrow can be tested.
//
//  aiming ──shutter──▶ capturing ──photo, confirm ON──▶ reviewing ──send──▶ send(pages) → aiming
//                          │                               │  ├─retake────▶ aiming (last page dropped)
//                          │                               │  └─add page──▶ aiming (pages kept, ≤ 4)
//                          ├──photo, confirm OFF──▶ send(pages) → aiming
//                          └──no frame──▶ aiming (or reviewing when pages are kept) + notice
//  aiming with kept pages ──review──▶ reviewing        discard ──▶ aiming, no pages

import Foundation

/// The photos of the next ask, and the step the user is at.
struct CaptureFlow: Equatable, Sendable {
    /// What answer mode shows.
    enum Phase: Equatable, Sendable {
        case aiming  // the live camera and the shutter
        case capturing  // the shutter was tapped, the photo is on its way
        case reviewing  // the photo replaces the preview: Retake, Send, Add page
    }

    /// What the caller must do after a step.
    enum Effect: Equatable, Sendable {
        case none
        /// Take the photo now, then call `photo(_:)` or `captureFailed(_:)`.
        case capture
        /// Send these pages as one ask. `tapped` is when its deadline clock started.
        case send(pages: [Data], tapped: ContinuousClock.Instant)
        case notice(Problem)
    }

    /// Why a photo, or one more page, was not possible.
    enum Problem: Equatable, Sendable {
        case noFrame  // the camera had no picture yet
        case unreadablePhoto  // a photo from the library that could not be read
        case pageLimit  // an ask carries at most `maxPages` photos
    }

    /// Photos per ask: the relay's limit.
    static let maxPages = 4

    private(set) var phase = Phase.aiming
    /// The photos taken so far for the next ask. The last one is what the review shows.
    private(set) var pages: [Data] = []
    /// Photos taken so far. It only goes up (`discard` keeps it): a view can use it as the trigger
    /// of the shutter's haptic.
    private(set) var shots = 0
    private var tap: Tap?

    /// The shutter tap a photo is on its way for.
    private struct Tap: Equatable, Sendable {
        let at: ContinuousClock.Instant
        let confirm: Bool
    }

    /// Whether the ask has room for one more photo.
    var canAddPage: Bool {
        pages.count < Self.maxPages
    }

    /// The shutter tap (or a photo picked from the library): aiming → capturing.
    ///
    /// - Parameters:
    ///   - confirm: `Bool`, the setting "Confirm before sending". With it off the photo is sent the moment it is taken.
    ///   - instant: `ContinuousClock.Instant`, the tap: where the deadline clock of a photo sent at once starts.
    /// - Returns: `Effect`, `capture`, or `none` when the tap does not count.
    mutating func shutter(confirm: Bool, at instant: ContinuousClock.Instant = .now) -> Effect {
        guard phase == .aiming else { return .none }
        phase = .capturing
        tap = Tap(at: instant, confirm: confirm)
        return .capture
    }

    /// The photo arrived. Confirm on: it is shown for review. Confirm off: it is sent at once, and the deadline clock
    /// started at the shutter tap.
    ///
    /// - Parameter jpeg: `Data`
    /// - Returns: `Effect`, `send`, or `none` when the photo is shown, or was discarded meanwhile.
    mutating func photo(_ jpeg: Data) -> Effect {
        guard phase == .capturing, let tap else { return .none }  // discarded meanwhile: the photo is dropped
        self.tap = nil
        pages.append(jpeg)
        shots += 1
        guard !tap.confirm else {
            phase = .reviewing
            return .none
        }
        return sendPages(tapped: tap.at)
    }

    /// There was no photo to take: back to where the user was.
    ///
    /// - Parameter problem: `Problem`, the reason.
    /// - Returns: `Effect`, a `notice` of it, or `none` when no photo was awaited any more.
    mutating func captureFailed(_ problem: Problem = .noFrame) -> Effect {
        guard phase == .capturing else { return .none }
        tap = nil
        phase = pages.isEmpty ? .aiming : .reviewing
        return .notice(problem)
    }

    /// Send: the pages go out as one ask.
    ///
    /// - Parameter instant: `ContinuousClock.Instant`, the tap on Send: the deadline clock starts there.
    /// - Returns: `Effect`, `send`, or `none` when no photo is under review.
    mutating func send(at instant: ContinuousClock.Instant = .now) -> Effect {
        guard phase == .reviewing, !pages.isEmpty else { return .none }
        return sendPages(tapped: instant)
    }

    /// Retake: the photo on screen is dropped, the camera is live again. Earlier pages are kept.
    mutating func retake() {
        guard phase == .reviewing else { return }
        pages.removeLast()
        phase = .aiming
    }

    /// Add page: the camera is live again for one more photo of the same ask.
    ///
    /// This is the only way to a second page, so refusing here keeps an ask within `maxPages`.
    ///
    /// - Returns: `Effect`, a `notice` when the ask is full, else `none`.
    mutating func addPage() -> Effect {
        guard phase == .reviewing else { return .none }
        guard canAddPage else { return .notice(.pageLimit) }
        phase = .aiming
        return .none
    }

    /// Back to the pages already taken, without taking another.
    mutating func review() {
        guard phase == .aiming, !pages.isEmpty else { return }
        phase = .reviewing
    }

    /// Forget everything: the camera is live, no page is kept. A photo still on its way is dropped.
    mutating func discard() {
        phase = .aiming
        pages = []
        tap = nil
    }

    /// Hands the pages over and starts again without any.
    ///
    /// - Parameter tapped: `ContinuousClock.Instant`, where the deadline clock of the ask starts.
    /// - Returns: `Effect`, always `send`.
    private mutating func sendPages(tapped: ContinuousClock.Instant) -> Effect {
        defer { pages = [] }
        phase = .aiming
        return .send(pages: pages, tapped: tapped)
    }
}
