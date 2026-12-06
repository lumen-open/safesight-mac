// SPDX-License-Identifier: Apache-2.0
// The cover coordinator on the main thread: a canvas for every display the OS lists, every display covered the moment
// macOS announces a change, a new display covered before any stream starts, and no plan from before a change shown
// after it. The presenter is a fake that records what it is asked to draw and the OS's lists are faked: no window is
// shown, no display is touched and nothing is captured.
import AppKit
import CoreGraphics
import Testing
@testable import SafeSightMacCover
@testable import SafeSightMacWatcher

@MainActor final class RecordingPresenter: CoverPresenter {
    var notice: CoverNotice?
    var applied: [[CoverPlan]] = []
    var removed = 0
    func apply(_ plans: [CoverPlan]) { applied.append(plans) }
    var keptUp = 0
    func keepUp() { keptUp += 1 }
    func removeAll() { removed += 1 }
    var last: [CoverPlan] { applied.last ?? [] }
    /// Why display `id` is covered whole in the last drawing (nil: it shows its judged plan).
    func whole(_ id: UInt32) -> FaultCause? { last.first { $0.display.id == id }?.wholeDisplay }
    func drawn(_ id: UInt32) -> Bool { last.contains { $0.display.id == id } }
}

/// The OS as the coordinator sees it: its display lists, a clock, and what the coordinator asked of the app.
@MainActor final class FakeOS {
    var list: DisplayList?
    var now: TimeInterval = 100
    var state = SystemState(displaysAsleep: false, sessionOnConsole: true)
    /// When set, `displaysAsleep` is read from the ids the coordinator asks about, as `SystemState.read` does: true when
    /// any of them is in this set.
    var asleep: Set<UInt32>?
    /// CoreGraphics' active list (nil: the listed displays).
    var active: [UInt32]?
    /// Seconds since the last keyboard, mouse or trackpad event (nil: cannot be read).
    var secondsSinceInput: TimeInterval?
    var flushes = 0, restarts = 0, topUps = 0
    /// The generations of the last capture restart and top-up asked for: their streams' frames carry them.
    var lastRestart = 0, lastTopUp = 0
    var judged: [UInt32] = []
    var required: [UInt32: Int] = [:]
}

@MainActor struct Rig {
    let presenter: RecordingPresenter
    let os: FakeOS
    let generations: GenerationCounter
    let coordinator: CoverCoordinator

    init(_ l: DisplayList) {
        let presenter = RecordingPresenter(), os = FakeOS(), generations = GenerationCounter()
        os.list = l
        let c = CoverCoordinator(presenter: presenter, generations: generations, read: { _ in os.list },
                                 flush: { os.flushes += 1 }, clock: { os.now },
                                 state: { ids in
                                     var s = os.state
                                     if let z = os.asleep { s.displaysAsleep = ids.contains { z.contains($0) } }
                                     return s
                                 },
                                 secondsSinceInput: { os.secondsSinceInput }, activeIDs: { os.active ?? os.list?.ids })
        c.restartCapture = { g in os.restarts += 1; os.lastRestart = g }
        c.topUpCapture = { g in os.topUps += 1; os.lastTopUp = g }
        c.judging = { j, r in os.judged = j; os.required = r }
        self.presenter = presenter; self.os = os; self.generations = generations; self.coordinator = c
    }

    func settle() { os.now += CoverCoordinator.settle; coordinator.tick() }
}

@MainActor @Suite struct CoverCoordinatorTests {
    let a = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
    let b = DisplayDescriptor(id: 2, bounds: CGRect(x: 300, y: 0, width: 300, height: 200))
    let c3 = DisplayDescriptor(id: 3, bounds: CGRect(x: 600, y: 0, width: 300, height: 200))

    func list(_ ds: [DisplayDescriptor]) -> DisplayList { DisplayList(displays: ds, main: 1) }

    /// Started, capture started once, and every display judged clean by its first stream.
    func judgedRig(_ ds: [DisplayDescriptor]) -> (Rig, Int) {
        let r = Rig(list(ds))
        r.coordinator.start()
        r.coordinator.restartNow()
        let g = r.os.lastRestart
        for d in ds { r.coordinator.deliver(.clear(d), generation: g) }
        return (r, g)
    }

    @Test func atStartEveryDisplayIsCoveredWholeBeforeAnyStreamStarts() {
        let r = Rig(list([a, b]))
        r.coordinator.start()
        #expect(r.os.restarts == 0, "capture starts later, when the detector is ready")
        #expect(r.presenter.last.map(\.display.id) == [1, 2], "a canvas for every display")
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay == .notYetJudged })
        #expect(r.os.flushes >= 1, "pushed to the screen at once")
        #expect(r.os.judged == [1, 2] && r.os.required == [1: 1, 2: 1])
    }

    @Test func theBeginCallbackCoversEveryDisplayBeforeItReturns() {
        let (r, g) = judgedRig([a, b])
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay == nil })
        let reconfiguration = DisplayReconfiguration { change, _ in
            switch change {
            case .willChange: r.coordinator.willChange()
            case .didChange: r.coordinator.didChange()
            }
        }
        let info = Unmanaged.passUnretained(reconfiguration).toOpaque()
        let drawnBefore = r.presenter.applied.count, flushesBefore = r.os.flushes
        // macOS calls the registered C callback with the begin flag, on the main thread, before applying the change.
        DisplayReconfiguration.callback(2, [.beginConfigurationFlag], info)
        #expect(r.presenter.applied.count > drawnBefore, "drawn inside the callback, before it returned")
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay == .displayChanging }, "every display")
        #expect(r.os.flushes > flushesBefore, "and pushed to the screen at once")
        // A plan judged before the change and arriving now lowers nothing.
        r.coordinator.deliver(.clear(a), generation: g)
        #expect(r.presenter.whole(1) == .displayChanging)
        // The change is applied: a third display. It gets its canvas, covered whole, before any stream starts.
        r.os.list = list([a, b, c3])
        DisplayReconfiguration.callback(3, [.addFlag], info)
        #expect(r.presenter.last.map(\.display.id) == [1, 2, 3])
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay != nil })
        #expect(r.os.restarts == 1, "capture restarts only once the change has settled")
        r.settle()
        #expect(r.os.restarts == 2)
        // The new streams' first judged frames lower displays 1 and 2; display 3 is past the limit.
        let g2 = r.generations.next()
        for d in [a, b, c3] { r.coordinator.deliver(.clear(d), generation: g2) }
        #expect(r.presenter.whole(1) == nil && r.presenter.whole(2) == nil)
        #expect(r.presenter.whole(3) == .tooManyDisplays)
        withExtendedLifetime(reconfiguration) {}
    }

    @Test func aNewDisplayStaysCoveredUntilItsOwnFirstJudgedFrame() {
        let (r, g) = judgedRig([a])
        r.os.list = list([a, b])
        r.coordinator.didChange()
        #expect(r.presenter.whole(1) == .displayChanging && r.presenter.whole(2) == .displayChanging)
        r.coordinator.deliver(.clear(b), generation: g)
        #expect(r.presenter.whole(2) != nil, "a plan from a stream started before it was attached")
        r.settle()
        let g2 = r.generations.next()
        r.coordinator.deliver(.clear(a), generation: g2)
        #expect(r.presenter.whole(1) == nil)
        #expect(r.presenter.whole(2) == .displayChanging, "the new display waits for its own first judged frame")
        r.coordinator.deliver(.clear(b), generation: g2)
        #expect(r.presenter.whole(2) == nil)
    }

    @Test func aDisplayNobodyAnnouncedIsCoveredAtTheNextDrawing() {
        let (r, g) = judgedRig([a])
        r.os.list = list([a, b])                           // no callback, no notification
        r.coordinator.deliver(.clear(a), generation: g)    // every drawing reads the lists first
        #expect(r.presenter.whole(2) == .displayChanging)
        #expect(r.presenter.whole(1) == .displayChanging, "handled like an announced change")
        #expect(r.coordinator.restartDue != nil)
    }

    @Test func theListsAreReadAgainOnEveryTick() {
        let (r, _) = judgedRig([a])
        r.os.list = list([a, b])
        r.coordinator.tick()
        #expect(r.presenter.drawn(2) && r.presenter.whole(2) != nil)
    }

    @Test func anAnnouncedChangeThatNeverFinishesIsTreatedAsFinished() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange()
        r.os.now += CoverCoordinator.unfinishedChange - 0.5
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil)
        r.os.now += 1
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold == nil)
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay != nil }, "still covered until judged")
        r.settle()
        #expect(r.os.restarts == 2)
    }

    @Test func sleepHoldsEveryCoverUntilWake() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.sleep)
        r.os.state.displaysAsleep = true
        r.os.now += 3600
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold == .displayChanging)
        r.coordinator.deliver(.clear(a), generation: r.generations.next())
        #expect(r.presenter.whole(1) != nil)
        #expect(r.os.restarts == 1, "no restart while asleep")
        r.os.state.displaysAsleep = false
        r.coordinator.didChange(.sleep)
        r.settle()
        #expect(r.os.restarts == 2)
    }

    @Test func aDisplayChangeWhileGoingToSleepDoesNotEndTheSleepHold() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.sleep)
        r.coordinator.willChange(.change)
        r.os.list = list([a])
        r.coordinator.didChange(.change)
        r.os.now += 5
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil, "still held for sleep")
        r.coordinator.deliver(.clear(a), generation: r.generations.next())
        #expect(r.presenter.whole(1) != nil)
        r.coordinator.didChange(.sleep)
        #expect(r.coordinator.coverage.hold == nil)
        #expect(r.presenter.whole(1) == .displayChanging, "covered until judged after wake")
    }

    @Test func aDisplayWithNoStreamIsRetriedAFewTimesAndStaysCovered() {
        // Display 2 is listed, but no stream ever starts for it; display 1 is judged.
        let r = Rig(list([a, b]))
        r.coordinator.start()
        r.coordinator.restartNow()
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        for (i, delay) in CoverCoordinator.topUpDelays.enumerated() {
            r.coordinator.fault(2, .noStream, generation: max(r.os.lastRestart, r.os.lastTopUp))
            #expect(r.presenter.whole(2) == .noStream)
            r.os.now += delay
            r.coordinator.tick()
            #expect(r.os.topUps == i + 1)
        }
        r.coordinator.fault(2, .noStream, generation: r.os.lastTopUp)
        r.os.now += 60
        r.coordinator.tick()
        #expect(r.os.topUps == CoverCoordinator.topUpDelays.count, "then not again until the next change")
        #expect(r.presenter.whole(2) == .noStream && r.presenter.whole(1) == nil)
    }

    @Test func aRequestTakesItsGenerationWhenItIsAskedFor() {
        // A display change after the request outranks it, however late its streams start.
        let (r, g) = judgedRig([a, b])
        r.coordinator.didChange()
        #expect(r.os.required.values.allSatisfy { $0 > g })
        r.settle()
        #expect(r.os.restarts == 2)
        #expect(r.os.lastRestart >= r.os.required[1] ?? .max, "a request made after the change is what lowers covers")
    }

    @Test func aDisplaySleepHoldEndsWhenTheDisplaysAreAwakeEvenWithoutItsNotification() {
        let (r, _) = judgedRig([a, b])
        r.os.state.displaysAsleep = true
        r.coordinator.willChange(.displaysAsleep)
        r.os.now += 600
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil, "still asleep")
        r.os.state.displaysAsleep = false
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold == nil, "awake: the hold ends without the display-wake notification")
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay != nil }, "every display stays covered until judged again")
        r.settle()
        #expect(r.os.restarts == 2)
    }

    @Test func aHoldIsNotEndedBeforeItsCheckDelay() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.displaysAsleep)
        r.os.now += 1
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil, "too soon: the displays may still be going to sleep")
    }

    @Test func aSessionHoldEndsWhenTheSessionIsOnTheConsoleAgain() {
        let (r, _) = judgedRig([a, b])
        r.os.state.sessionOnConsole = false
        r.coordinator.willChange(.session)
        r.os.now += 60
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil)
        r.os.state.sessionOnConsole = true
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold == nil)
    }

    @Test func aSleepHoldEndsOnlyAfterTenSecondsAwakeWithDisplaysOnAndTheSessionBack() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.sleep)
        r.os.now += 9
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil, "the Mac may still be going to sleep")
        r.os.state.sessionOnConsole = false
        r.os.now += 5
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold != nil, "the session is away")
        r.os.state.sessionOnConsole = true
        r.coordinator.tick()
        #expect(r.coordinator.coverage.hold == nil)
    }

    @Test func whenTheListsCannotBeReadEveryDisplayStaysCovered() {
        let (r, _) = judgedRig([a, b])
        r.os.list = nil
        r.coordinator.tick()
        #expect(r.presenter.last.map(\.display.id) == [1, 2], "the last known displays keep their canvases")
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay != nil })
    }

    @Test func theJudgingQueueIsToldWhatToJudgeCountedFromTheOSLists() {
        let (r, _) = judgedRig([a, b, c3])
        #expect(r.os.judged == [1, 2])
        let before = r.os.required
        r.coordinator.didChange()
        #expect(r.os.required.allSatisfy { $0.value > (before[$0.key] ?? .max) }, "every display's required generation was raised")
    }

    @Test func tryAgainKeepsEveryDisplayCoveredWhileItRestarts() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.restart()
        #expect(r.presenter.removed == 0, "no cover comes down")
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay == .notYetJudged })
    }

    @Test func stopRemovesEveryCoverAndLatePlansDrawNothing() {
        let (r, g) = judgedRig([a, b])
        r.coordinator.stop()
        #expect(r.presenter.removed == 1)
        let drawn = r.presenter.applied.count
        r.coordinator.deliver(.clear(a), generation: g)
        r.coordinator.willChange()
        r.coordinator.didChange()
        r.coordinator.tick()
        #expect(r.presenter.applied.count == drawn)
    }

    /// A copy that took over from a stuck copy: with the other copy "alive", clean frames from any number of fresh
    /// streams lower nothing; once it is gone, capture restarts at once, a frame from a stream started before lowers
    /// nothing, and a frame from the new stream lowers its display's cover.
    @Test func whileTheOtherCopyRunsEveryDisplayStaysWholeAndOnlyAFrameFromAfterItLowersACover() {
        let r = Rig(list([a, b]))
        r.coordinator.waitForOtherCopy()
        r.coordinator.start()
        var alive = true, rounds = 0
        while alive {
            r.coordinator.restartNow()
            for d in [a, b] { r.coordinator.deliver(.clear(d), generation: r.os.lastRestart) }
            #expect(r.presenter.last.allSatisfy { $0.wholeDisplay != nil }, "round \(rounds)")
            r.os.now += 1; r.coordinator.tick()
            rounds += 1
            alive = rounds < 100
        }
        r.coordinator.restart()                             // Try again keeps the wait
        r.coordinator.restartNow()
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        #expect(r.presenter.whole(1) != nil && r.coordinator.waitingForOtherCopy)
        let before = r.os.lastRestart, restarts = r.os.restarts, drawn = r.presenter.applied.count
        let from = r.coordinator.otherCopyGone()
        #expect(!r.coordinator.waitingForOtherCopy)
        #expect(r.os.restarts == restarts + 1 && r.os.lastRestart >= from && from > before, "capture restarted at once")
        #expect(r.presenter.applied.count > drawn && r.presenter.last.allSatisfy { $0.wholeDisplay == .notYetJudged })
        r.coordinator.deliver(.clear(a), generation: before)
        #expect(r.presenter.whole(1) != nil, "captured before it was gone")
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        #expect(r.presenter.whole(1) == nil && r.presenter.whole(2) != nil)
        // Called again (the app is told once, but say it were twice): nothing restarts, nothing goes back up.
        r.coordinator.otherCopyGone()
        #expect(r.os.restarts == restarts + 1 && r.presenter.whole(1) == nil)
    }

    /// The stuck copy ends during a hold (the displays changing): capture restarts once the hold is over, and its
    /// frames still count.
    @Test func theOtherCopyEndingDuringAHoldRestartsCaptureAfterIt() {
        let r = Rig(list([a]))
        r.coordinator.waitForOtherCopy()
        r.coordinator.start()
        r.coordinator.willChange()
        let restarts = r.os.restarts
        let from = r.coordinator.otherCopyGone()
        #expect(r.os.restarts == restarts, "not during the change")
        r.coordinator.didChange()
        r.settle()
        #expect(r.os.restarts > restarts && r.os.lastRestart >= from)
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        #expect(r.presenter.whole(1) == nil)
    }

    @Test func aFailedDetectorCoversADisplayAttachedLater() {
        let (r, _) = judgedRig([a])
        r.coordinator.detectorFailed()
        r.os.list = list([a, b])
        r.coordinator.didChange()
        #expect(r.presenter.last.map(\.display.id) == [1, 2])
        #expect(r.presenter.last.allSatisfy { $0.wholeDisplay == .detectorUnavailable })
    }

    /// At the lock screen every display stays covered whole, below it, and nothing judged lowers a cover; at the unlock
    /// the canvases are already there, covered whole until judged by restarted streams. None is taken off on the way.
    @Test func atTheLockScreenEveryDisplayStaysCoveredWholeUnderItAndStaysSoAtTheUnlock() {
        let (r, g) = judgedRig([a, b])
        #expect(r.presenter.whole(1) == nil, "judged clean")
        let removed = r.presenter.removed
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        #expect(r.presenter.removed == removed, "not taken off: they sit below the lock screen")
        #expect(r.presenter.whole(1) != nil && r.presenter.whole(2) != nil)
        #expect(!r.coordinator.waitingForLockScreen)
        r.coordinator.deliver(.clear(a), generation: g)
        r.os.now += 1; r.coordinator.tick()
        #expect(r.presenter.whole(1) != nil, "still covered whole while locked")
        // Unlocked: still covered whole, until judged by restarted streams.
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: false)
        r.os.now += 1; r.coordinator.tick()
        #expect(r.presenter.removed == removed, "never taken off")
        #expect(r.presenter.whole(1) != nil && r.presenter.whole(2) != nil)
        r.coordinator.deliver(.clear(a), generation: g)
        #expect(r.presenter.whole(1) != nil, "a plan from before the lock never lowers the cover")
    }

    /// The lock screen seen, then no longer seen while the screen is still locked: the canvases are taken off after
    /// `lockScreenGone`, so a cover never stands in front of the password field; seen again, they go back under it.
    /// While it is seen, nothing is drawn again at every tick.
    @Test func aLockScreenThatGoesWhileLockedTakesTheCanvasesOff() {
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        let removed = r.presenter.removed, applied = r.presenter.applied.count
        r.os.now += 0.25; r.coordinator.tick()
        #expect(r.presenter.applied.count == applied, "seen: not drawn again at every tick")
        r.os.state.lockScreenUp = false
        r.os.now += CoverCoordinator.lockScreenRecheck; r.coordinator.tick()
        #expect(r.presenter.removed == removed, "just gone: kept a moment (the unlock may be under way)")
        r.os.now += CoverCoordinator.lockScreenGone; r.coordinator.tick()
        #expect(r.presenter.removed > removed, "gone while still locked: taken off")
        let after = r.presenter.applied.count
        r.os.state.lockScreenUp = true
        r.os.now += CoverCoordinator.lockScreenRecheck; r.coordinator.tick()
        #expect(r.presenter.applied.count > after && r.presenter.whole(1) != nil, "back under the lock screen")
    }

    /// An unlock notice makes the OS's state be read at once: once it says unlocked, every display is drawn covered whole
    /// there and then, not up to a tick later with the desktop bare meanwhile. A notice the OS does not bear out (any app
    /// can post one) draws nothing and ends nothing.
    @Test func anUnlockNoticeDrawsEveryDisplayCoveredWholeAtOnce() {
        let (r, g) = judgedRig([a, b])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        let applied = r.presenter.applied.count
        r.coordinator.lockMayHaveChanged()
        #expect(r.presenter.applied.count == applied, "still locked: a false notice draws nothing")
        #expect(r.coordinator.coverage.holds.contains(.locked))
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: false)
        r.coordinator.lockMayHaveChanged()     // no tick
        #expect(r.presenter.applied.count > applied, "drawn at the notice")
        #expect(r.presenter.whole(1) != nil && r.presenter.whole(2) != nil)
        #expect(r.coordinator.coverage.holds.isEmpty)
        r.coordinator.deliver(.clear(a), generation: g)
        #expect(r.presenter.whole(1) != nil, "a plan from before the lock never lowers the cover")
    }

    /// Back from another session with the lock screen long since drawn: the session's return also ends the lock hold at
    /// once when the OS says the owner is back, so the displays are drawn covered whole there and then.
    @Test func aSessionReturnDrawsEveryDisplayCoveredWholeAtOnce() {
        let (r, _) = judgedRig([a, b])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: false, lockScreenUp: true)
        r.coordinator.willChange(.session)
        #expect(r.coordinator.coverage.holds == [.session, .locked])
        r.os.now += CoverCoordinator.lockScreenWait + 5; r.coordinator.tick()
        let applied = r.presenter.applied.count
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true)
        r.coordinator.didChange(.session)      // no tick
        #expect(r.coordinator.coverage.holds.isEmpty)
        #expect(r.presenter.applied.count > applied, "drawn at the return")
        #expect(r.presenter.whole(1) != nil && r.presenter.whole(2) != nil)
    }

    /// The first live run: the canvas left the window list about three seconds after ⌃⌘Q, before the lock screen was
    /// drawn, and the desktop was in sight meanwhile. The canvases now stay, covered whole, until the lock screen is seen
    /// over every display (they sit below its level, so never over the password field), or `lockScreenWait` has passed.
    @Test func whileTheScreenLocksEveryDisplayStaysCoveredWholeUntilTheLockScreenIsDrawn() {
        let (r, _) = judgedRig([a, b])
        #expect(r.presenter.whole(1) == nil, "judged clean")
        let removed = r.presenter.removed
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
        r.coordinator.tick()
        #expect(r.presenter.removed == removed, "not taken off before the lock screen is drawn")
        #expect(r.presenter.whole(1) != nil && r.presenter.whole(2) != nil, "covered whole meanwhile")
        #expect(r.coordinator.waitingForLockScreen)
        r.os.now += 1; r.coordinator.tick()
        #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil, "still covered whole a second later")
        // The lock screen is drawn: the canvases stay under it.
        r.os.state.lockScreenUp = true
        r.os.now += 0.25; r.coordinator.tick()
        #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil)
        #expect(!r.coordinator.waitingForLockScreen)
    }

    @Test func aLockScreenNeverSeenStillTakesTheCanvasesOffInTime() {
        let (r, _) = judgedRig([a])
        let removed = r.presenter.removed
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
        r.coordinator.tick()
        #expect(r.presenter.removed == removed)
        r.os.now += CoverCoordinator.lockScreenWait + 0.1; r.coordinator.tick()
        #expect(r.presenter.removed > removed, "a cover must never be what stands in front of the password field")
    }

    @Test func theLockScreenRuleCoversEveryDisplayWhole() {
        let d1 = CGRect(x: 0, y: 0, width: 300, height: 200), d2 = CGRect(x: 300, y: 0, width: 300, height: 200)
        #expect(SystemState.lockScreenCovers([d1, d2], shields: [d1, d2]))
        #expect(SystemState.lockScreenCovers([d1, d2], shields: [CGRect(x: 0, y: 0, width: 600, height: 200)]))
        #expect(!SystemState.lockScreenCovers([d1, d2], shields: [d1]), "one display still uncovered")
        #expect(!SystemState.lockScreenCovers([d1], shields: [CGRect(x: 0, y: 0, width: 300, height: 30)]), "a strip is not the lock screen")
        #expect(!SystemState.lockScreenCovers([], shields: [d1]))
    }

    @Test func anotherSessionOnTheConsoleKeepsEveryCoverOnlyUnderTheLoginWindow() {
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: false, lockScreenUp: true)
        r.coordinator.willChange(.session)
        #expect(r.presenter.removed == 0 && r.presenter.whole(1) != nil, "under the login window, covered whole")
        r.os.state.lockScreenUp = false
        r.os.now += CoverCoordinator.lockScreenRecheck; r.coordinator.tick()
        r.os.now += CoverCoordinator.lockScreenGone; r.coordinator.tick()
        #expect(r.presenter.removed > 0, "not seen over it: taken off")
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true)
        r.coordinator.didChange(.session)
        r.os.now += 1; r.coordinator.tick()
        #expect(r.presenter.whole(1) != nil)
    }
}

/// Display sleep, sleep and the lock keep every display covered whole: a display that drops out of the OS's lists keeps
/// its canvas until it is back and judged, or gone for good.
@MainActor @Suite struct DisplaySleepCoverTests {
    let a = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
    let b = DisplayDescriptor(id: 2, bounds: CGRect(x: 300, y: 0, width: 300, height: 200))
    func list(_ ds: [DisplayDescriptor]) -> DisplayList { DisplayList(displays: ds, main: 1) }

    func judgedRig(_ ds: [DisplayDescriptor]) -> (Rig, Int) {
        let r = Rig(list(ds))
        r.coordinator.start()
        r.coordinator.restartNow()
        let g = r.os.lastRestart
        for d in ds { r.coordinator.deliver(.clear(d), generation: g) }
        return (r, g)
    }

    /// Every drawing from `from` on has display `id`, covered whole, and no canvas was taken off.
    func coveredThroughout(_ r: Rig, _ id: UInt32, from: Int, removed: Int) -> Bool {
        r.presenter.removed == removed && r.presenter.applied[from...].allSatisfy { plans in
            plans.first { $0.display.id == id }?.wholeDisplay != nil
        }
    }

    /// Live run 15, display sleep 2, in the order it happened: the displays sleep (covered whole), the display drops
    /// out of the OS's lists while asleep (its canvas was taken off), the wake notification comes while it is still out
    /// (taken off again), and it comes back 0.17 s later, when its canvas was drawn again, after loginwindow had lowered
    /// its shield: about 0.11 s bare. Now its canvas stays, covered whole, from the sleep to the first judged frame
    /// after the wake, with no drawing in between that leaves it out.
    @Test func aDisplayThatLeavesTheListsWhileAsleepKeepsItsCoverUntilItIsJudgedAgain() {
        let (r, _) = judgedRig([a])
        #expect(r.presenter.whole(1) == nil, "judged clean")
        let from = r.presenter.applied.count, removed = r.presenter.removed
        r.coordinator.willChange(.displaysAsleep)                    // 119.479: whole=displayChanging
        r.os.asleep = [1]
        r.os.now += 0.27; r.os.list = list([])                       // 119.750: the display leaves the lists
        r.coordinator.tick()
        r.os.now += 8.6
        r.os.asleep = []
        r.coordinator.didChange(.displaysAsleep)                     // 128.329: the wake, the display still out
        #expect(r.coordinator.coverage.holds.isEmpty)
        r.os.now += 0.175; r.os.list = list([a])                     // 128.504: the display is back
        r.coordinator.tick()
        r.settle()
        #expect(r.presenter.applied.count > from)
        #expect(coveredThroughout(r, 1, from: from, removed: removed), "never drawn without display 1 covered whole")
        // The first judged frame from a stream started after the wake lowers it, as always.
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        #expect(r.presenter.whole(1) == nil)
    }

    /// The same with the lock: the displays sleep, the screen locks, the display drops out, and it all comes back.
    @Test func aDisplayThatLeavesTheListsWhileLockedKeepsItsCover() {
        let (r, _) = judgedRig([a])
        let from = r.presenter.applied.count, removed = r.presenter.removed
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1]
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
        r.os.now += 0.3; r.os.list = list([]); r.coordinator.tick()
        r.os.now += 30; r.coordinator.tick()
        #expect(r.presenter.removed == removed, "no display listed: nothing in sight, kept")
        r.os.list = list([a]); r.os.asleep = []
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.didChange(.displaysAsleep)
        r.os.now += 0.25; r.coordinator.tick()
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true)
        r.coordinator.lockMayHaveChanged()
        #expect(r.coordinator.coverage.holds.isEmpty)
        #expect(coveredThroughout(r, 1, from: from, removed: removed))
    }

    /// A display that is gone for good (unplugged while the Mac slept) has its canvas taken off `departedKeep` after the
    /// last hold ended, not before, and not while a hold is still on.
    @Test func aDisplayGoneForGoodIsLetGo() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.sleep)
        r.os.list = list([a]); r.os.now += 0.3; r.coordinator.tick()
        #expect(r.presenter.drawn(2) && r.presenter.whole(2) != nil, "kept while asleep")
        r.os.now += 3600; r.coordinator.tick()
        #expect(r.presenter.drawn(2), "however long the hold")
        r.coordinator.didChange(.sleep)
        r.os.now += CoverCoordinator.departedKeep - 0.5; r.coordinator.tick()
        #expect(r.presenter.drawn(2), "still kept just after the wake")
        r.os.now += 0.6; r.coordinator.tick()
        #expect(!r.presenter.drawn(2), "gone for good: let go")
        #expect(r.presenter.drawn(1))
        #expect(r.coordinator.shown.map(\.display.id) == [1])
    }

    /// With no hold at all (a display that drops out while awake, nothing announced), the canvas still stays covered
    /// whole for `departedKeep`, then goes. A display that becomes a mirror (no canvas of its own) is let go at once.
    @Test func aDisplayThatDropsOutWhileAwakeIsLetGoAfterTheKeep() {
        let (r, _) = judgedRig([a, b])
        r.os.list = list([a]); r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil)
        r.os.now += CoverCoordinator.departedKeep - 0.5; r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil, "kept for the whole keep")
        r.os.now += 0.6; r.coordinator.tick()
        #expect(!r.presenter.drawn(2))
        let (m, _) = judgedRig([a, b])
        m.os.list = DisplayList(displays: [a], mirrors: [2: 1], main: 1); m.coordinator.tick()
        #expect(!m.presenter.drawn(2), "a mirror shows its source's covers")
    }

    /// macOS saying the display was removed (unplugged; display sleep never says so) lets it go at once, whether the
    /// word comes before the lists drop it or after it was already kept.
    @Test func aDisplayMacOSSaysWasRemovedIsLetGoAtOnce() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.change)
        r.os.list = list([a]); r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil, "kept until macOS says why it left")
        r.coordinator.displayRemoved(2)
        #expect(!r.presenter.drawn(2), "removed: let go at once, even during the change")
        r.coordinator.didChange(.change)
        #expect(!r.presenter.drawn(2))
        // Said first: never kept.
        let (q, _) = judgedRig([a, b])
        q.coordinator.displayRemoved(2)
        q.os.list = list([a]); q.coordinator.tick()
        #expect(!q.presenter.drawn(2))
        // Plugged in again: kept again the next time it drops out.
        q.os.list = list([a, b]); q.coordinator.tick()
        q.os.list = list([a]); q.coordinator.tick()
        #expect(q.presenter.whole(2) != nil)
    }

    /// A monitor that takes long to come back from sleep (20 s after the wake) keeps its canvas, covered whole, the whole
    /// time, and is never drawn without it.
    @Test func aMonitorThatComesBackLateKeepsItsCover() {
        let (r, _) = judgedRig([a, b])
        let from = r.presenter.applied.count, removed = r.presenter.removed
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1, 2]
        r.os.list = list([a]); r.os.now += 0.3; r.coordinator.tick()
        r.os.now += 60
        r.os.asleep = []
        r.coordinator.didChange(.displaysAsleep)
        for _ in 0..<80 { r.os.now += 0.25; r.coordinator.tick() }   // 20 s awake, display 2 still out
        r.os.list = list([a, b]); r.coordinator.tick()
        r.settle()
        #expect(coveredThroughout(r, 2, from: from, removed: removed), "display 2 covered whole in every drawing")
    }

    /// The main display leaving (a laptop's lid closed with a monitor attached): the monitor becomes the main display and
    /// moves to where it was. Its old place is now the monitor's, covered by the monitor's own canvas, so the old canvas
    /// is let go at once rather than standing over the monitor.
    @Test func whenTheMainDisplayLeavesItsCanvasIsLetGoWhereAnotherDisplayNowStands() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.change)
        let moved = DisplayDescriptor(id: 2, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        r.os.list = DisplayList(displays: [moved], main: 2); r.coordinator.tick()
        #expect(!r.presenter.drawn(1), "its place is display 2's now")
        #expect(r.presenter.whole(2) != nil)
        #expect(r.coordinator.shown.map(\.display.id) == [2])
    }

    /// Locked, every display drops out of the lists (display sleep), and at the wake the display is back before the lock
    /// screen is drawn on it: no lock screen counts as seen while nothing was listed, so the canvas stays, covered whole,
    /// waiting for it afresh for up to `lockScreenWait` (the lock screen was seen before, or the wake ends a display-sleep
    /// hold), and is taken off only if it never comes.
    @Test func aWakeWhileLockedWaitsForTheLockScreenAfresh() {
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        let removed = r.presenter.removed
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1]
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true)
        r.os.list = list([]); r.os.now += 0.3; r.coordinator.tick()
        r.os.now += 600; r.coordinator.tick()
        #expect(r.coordinator.waitingForLockScreen, "no display listed: nothing counts as the lock screen seen")
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
        r.os.list = list([a]); r.os.asleep = []
        r.coordinator.didChange(.displaysAsleep)
        r.os.now += 0.25; r.coordinator.tick()
        #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil, "back, lock screen not drawn yet: covered")
        #expect(r.coordinator.waitingForLockScreen)
        r.os.now += CoverCoordinator.lockScreenWait - 1; r.coordinator.tick()
        #expect(r.presenter.removed == removed, "still waiting for a slow lock screen")
        r.os.state.lockScreenUp = true
        r.os.now += 0.2; r.coordinator.tick()
        #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil, "under the lock screen now")
        // Never seen, the displays sleeping with their notification: the wait starts again at the wake, and if the lock
        // screen is never drawn the canvas is taken off once it is over, never what stands in front of the password.
        let (p, _) = judgedRig([a])
        p.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true)
        p.coordinator.tick()
        p.coordinator.willChange(.displaysAsleep)
        p.os.asleep = [1]
        p.os.list = list([]); p.os.now += 0.3; p.coordinator.tick()
        p.os.now += 600; p.coordinator.tick()
        #expect(p.presenter.removed == 0, "asleep: nothing looked at")
        p.os.list = list([a]); p.os.asleep = []
        p.coordinator.didChange(.displaysAsleep)
        p.os.now += 0.25; p.coordinator.tick()
        #expect(p.presenter.removed == 0 && p.presenter.whole(1) != nil, "covered at the wake")
        p.os.now += CoverCoordinator.lockScreenWait + 0.2; p.coordinator.tick()
        #expect(p.presenter.removed > 0)
        // Never seen, every display out of the lists with no notification: that is no reason to wait again. The canvas
        // comes off when the first wait is over and stays off when the display is back, until the lock screen is seen.
        let (q, _) = judgedRig([a])
        q.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true)
        q.os.list = list([]); q.coordinator.tick()
        q.os.now += 600; q.coordinator.tick()
        #expect(q.presenter.removed > 0, "the wait for a lock screen never seen is over")
        let applied = q.presenter.applied.count
        q.os.list = list([a]); q.os.now += 0.25; q.coordinator.tick()
        #expect(q.presenter.applied.count == applied, "back: not drawn again")
        q.os.state.lockScreenUp = true
        q.os.now += CoverCoordinator.lockScreenRecheck; q.coordinator.tick()
        #expect(q.presenter.applied.count > applied && q.presenter.whole(1) != nil, "back under the lock screen once it is seen")
    }

    /// A display plugged in while locked gets its canvas, covered whole, at once; the canvases stay while the lock
    /// screen spreads to it.
    @Test func aDisplayPluggedInWhileLockedIsCoveredUnderTheLockScreen() {
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        let removed = r.presenter.removed
        r.os.list = list([a, b]); r.os.state.lockScreenUp = false     // not yet over display 2
        r.os.now += 0.25; r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil && r.presenter.whole(1) != nil)
        // The lock screen takes 3 s to reach the new display: it is waited for afresh, as at the lock.
        for _ in 0..<12 { r.os.now += 0.25; r.coordinator.tick() }
        #expect(r.presenter.removed == removed && r.presenter.whole(2) != nil, "still waiting for it at 3 s")
        r.os.state.lockScreenUp = true
        r.os.now += 0.25; r.coordinator.tick()
        r.os.now += 2; r.coordinator.tick()
        #expect(r.presenter.removed == removed && r.presenter.whole(2) != nil)
        // The lock screen had already been gone from display 1 for 8 s (a lag) when display 2 joined: the new display
        // still gets the whole wait from when it joined, not what was left of the old one.
        let (p, _) = judgedRig([a])
        p.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        p.coordinator.tick()
        let pRemoved = p.presenter.removed
        p.os.state.lockScreenUp = false
        for _ in 0..<32 { p.os.now += 0.25; p.coordinator.tick() }      // 8 s gone
        p.os.list = list([a, b])
        for _ in 0..<12 { p.os.now += 0.25; p.coordinator.tick() }      // 3 s after the join: 11 s since it went
        #expect(p.presenter.removed == pRemoved && p.presenter.whole(2) != nil, "the joiner's own wait")
        p.os.state.lockScreenUp = true
        p.os.now += 0.25; p.coordinator.tick()
        #expect(p.presenter.removed == pRemoved && p.presenter.whole(1) != nil && p.presenter.whole(2) != nil)
        // One that never reaches it: taken off once the wait is over.
        let (q, _) = judgedRig([a])
        q.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        q.coordinator.tick()
        q.os.list = list([a, b]); q.os.state.lockScreenUp = false
        q.os.now += 0.25; q.coordinator.tick()
        q.os.now += CoverCoordinator.lockScreenWait + 0.5; q.coordinator.tick()
        #expect(q.presenter.removed > 0)
    }

    /// At an unlock the lock screen goes a moment before the session says unlocked. The canvases stay up, covered whole,
    /// through a lag of up to `lockScreenGone` (as long as the wait at the lock), and the unlock draws every display
    /// covered whole until judged. Only a lock screen gone longer than that while the session stays locked takes them off.
    @Test func aLockFlagThatLagsAtUnlockNeverLeavesTheScreenBare() {
        #expect(CoverCoordinator.lockScreenGone == CoverCoordinator.lockScreenWait)
        for lag in [0.5, 3.0, 9.5] {
            let (r, _) = judgedRig([a])
            r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
            r.coordinator.tick()
            let removed = r.presenter.removed
            r.os.state.lockScreenUp = false
            var t = 0.0
            while t < lag { r.os.now += 0.25; t += 0.25; r.coordinator.tick() }
            #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil, "lag \(lag): kept, covered whole")
            let drawn = r.presenter.applied.count
            r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true)
            r.coordinator.lockMayHaveChanged()
            #expect(r.presenter.applied.count > drawn && r.presenter.whole(1) != nil, "lag \(lag): covered whole at the unlock")
        }
    }

    /// An unlocked display sleep of five minutes, with the display out of every list (as in the virtual Mac): the asleep
    /// state is read for the kept display too, so the hold stays and the canvas with it, and the first drawing at the
    /// wake has it covered whole. Also when the asleep state cannot be read for a display out of the lists: with no
    /// display listed, the sleep is never taken as over.
    @Test func aLongUnlockedDisplaySleepKeepsTheCanvasToTheWake() {
        for readable in [true, false] {
            let (r, _) = judgedRig([a])
            let from = r.presenter.applied.count, removed = r.presenter.removed
            r.coordinator.willChange(.displaysAsleep)
            r.os.asleep = readable ? [1] : []
            r.os.list = list([]); r.os.now += 0.3; r.coordinator.tick()
            for _ in 0..<300 { r.os.now += 1; r.coordinator.tick() }
            #expect(r.coordinator.coverage.holds.contains(.displaysAsleep), "readable \(readable): still asleep")
            #expect(r.presenter.whole(1) != nil, "readable \(readable): kept for the whole sleep")
            r.os.asleep = []; r.os.list = list([a])
            r.coordinator.didChange(.displaysAsleep)
            #expect(r.presenter.whole(1) != nil, "readable \(readable): covered whole at the first drawing of the wake")
            #expect(coveredThroughout(r, 1, from: from, removed: removed), "readable \(readable)")
        }
    }

    /// Two displays sleep; display 1 wakes and is listed again while display 2 still sleeps, out of the lists. The asleep
    /// state is read for display 2 too, so the display-sleep hold stays and display 2 keeps its canvas for as long as it
    /// sleeps (here 20 s), covered whole at its wake.
    @Test func aDisplayStillAsleepWhenAnotherWakesKeepsItsCanvas() {
        let (r, _) = judgedRig([a, b])
        let from = r.presenter.applied.count, removed = r.presenter.removed
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1, 2]
        r.os.list = list([]); r.os.now += 0.3; r.coordinator.tick()
        r.os.now += 60; r.coordinator.tick()
        r.os.asleep = [2]; r.os.list = list([a])                       // display 1 awake, no notification yet
        for _ in 0..<80 { r.os.now += 0.25; r.coordinator.tick() }
        #expect(r.coordinator.coverage.holds.contains(.displaysAsleep), "display 2 still asleep")
        #expect(r.presenter.whole(2) != nil, "display 2 kept while it sleeps")
        r.os.asleep = []; r.os.list = list([a, b])
        r.coordinator.didChange(.displaysAsleep)
        r.settle()
        #expect(coveredThroughout(r, 2, from: from, removed: removed), "display 2 covered whole in every drawing")
    }

    /// The wake notification is lost, and a kept display reads asleep for ever while display 1 is awake and listed: the
    /// kept display holds the sleep on only for `departedKeep` of display 1 awake, so display 1 is not held covered whole
    /// with no end. Display 2 keeps its canvas the usual `departedKeep` after that.
    @Test func aLostWakeNoticeNeverHoldsTheDisplayInUseCoveredForEver() {
        let (r, _) = judgedRig([a, b])
        r.os.asleep = [1, 2]
        r.coordinator.willChange(.displaysAsleep)
        r.os.list = list([a]); r.os.now += 0.3; r.coordinator.tick()
        r.os.list = list([]); r.os.now += 0.3; r.coordinator.tick()
        r.os.now += 60; r.coordinator.tick()
        r.os.asleep = [2]; r.os.list = list([a])                       // display 1 wakes; no notification ever comes
        var t = 0.0
        while t < CoverCoordinator.departedKeep - 1 { r.os.now += 0.25; t += 0.25; r.coordinator.tick() }
        #expect(r.coordinator.coverage.holds.contains(.displaysAsleep), "display 2 still counts for a while")
        while t < CoverCoordinator.departedKeep + 3 { r.os.now += 0.25; t += 0.25; r.coordinator.tick() }
        #expect(!r.coordinator.coverage.holds.contains(.displaysAsleep), "then display 1 is back to the judged path")
        #expect(r.presenter.whole(2) != nil, "display 2 still kept, covered whole")
        // The displays go to sleep again while display 2 is still kept: display 1's time awake is counted afresh.
        r.coordinator.willChange(.displaysAsleep)
        for _ in 0..<20 { r.os.now += 0.25; r.coordinator.tick() }
        #expect(r.coordinator.coverage.holds.contains(.displaysAsleep), "a new sleep: not ended by the last one's count")
        for _ in 0..<(4 * 3600) { r.os.now += 0.25; r.coordinator.tick() }
        #expect(!r.coordinator.coverage.holds.contains(.displaysAsleep), "an hour on")
    }

    /// Locked with the lock screen never seen, display 2 leaving and coming back every 5 s for two minutes: the wait
    /// for the lock screen is not started again by its returns, so the canvases come off when the first wait is over.
    /// The same when every display leaves and comes back. Once the lock screen has been seen, one join starts the wait
    /// again (a display plugged in while locked, above).
    @Test func aDisplayThatKeepsComingBackCannotPutOffTheWaitForALockScreenNeverSeen() {
        for allGo in [false, true] {
            let (r, _) = judgedRig([a, b])
            r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
            r.coordinator.tick()
            let removed = r.presenter.removed
            var t = 0.0, on = true, offAt: Double?, appliedAtOff = 0
            while t < 120 {
                r.os.now += 0.25; t += 0.25
                if t.truncatingRemainder(dividingBy: 5) == 0 { on.toggle(); r.os.list = list(on ? [a, b] : allGo ? [] : [a]) }
                r.coordinator.tick()
                if offAt == nil, r.presenter.removed > removed { offAt = t; appliedAtOff = r.presenter.applied.count }
            }
            #expect(offAt.map { $0 <= CoverCoordinator.lockScreenWait + 0.5 } ?? false, "all go \(allGo): off at \(String(describing: offAt))")
            #expect(r.presenter.applied.count == appliedAtOff, "all go \(allGo): and never drawn again while it is not seen")
        }
    }

    /// The lock screen was seen, then missed just before the displays slept; an hour later they wake with the lock screen
    /// not drawn yet. The wait starts at the wake, so the canvases stay; if it is never drawn, they come off when that
    /// wait is over.
    @Test func aLockScreenMissedJustBeforeASleepDoesNotUncoverAtTheWake() {
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick(); r.os.now += 1; r.coordinator.tick()
        r.os.state.lockScreenUp = false
        r.os.now += 1; r.coordinator.tick()                            // missed from now
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1]
        for _ in 0..<(4 * 3600) { r.os.now += 0.25; r.coordinator.tick() }
        let before = r.presenter.removed
        r.os.asleep = []
        r.coordinator.didChange(.displaysAsleep)
        #expect(r.presenter.removed == before && r.presenter.whole(1) != nil, "covered at the wake")
        r.os.now += 0.5; r.coordinator.tick()
        #expect(r.presenter.removed == before && r.presenter.whole(1) != nil, "and just after")
        r.os.now += CoverCoordinator.lockScreenWait; r.coordinator.tick()
        #expect(r.presenter.removed > before, "never drawn: off once the wait is over")
    }

    /// A canvas kept for a display that left is drawn, but it is not one of the listed displays' plans: the repair card
    /// and the status go by those, so it never puts the card or a fault on the display the owner is working on.
    @Test func aKeptDisplayNeverCountsForTheRepairCardOrTheStatus() {
        let (r, _) = judgedRig([a, b])
        r.os.list = list([a]); r.coordinator.tick()
        r.settle()                                                     // the change settles; display 1 is judged again
        r.coordinator.deliver(.clear(a), generation: r.os.lastRestart)
        #expect(r.presenter.whole(1) == nil && r.presenter.whole(2) != nil, "display 2 kept, covered whole")
        #expect(r.coordinator.shown.map(\.display.id) == [1, 2])
        #expect(r.coordinator.listedShown.map(\.display.id) == [1])
        #expect(r.coordinator.listedShown.allSatisfy { $0.wholeDisplay == nil }, "nothing for the card or the status")
    }

    /// A ten-minute lock with the lock screen seen: the canvases are handed to the presenter once, not at every look;
    /// while the displays sleep during the lock, nothing is looked for at all.
    @Test func aLongLockDrawsOnceAndLooksForNothingWhileAsleep() {
        final class Count { var n = 0 }
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: true)
        r.coordinator.tick()
        let applied = r.presenter.applied.count, removed = r.presenter.removed
        for _ in 0..<600 { r.os.now += 1; r.coordinator.tick() }
        #expect(r.presenter.applied.count - applied <= 1, "\(r.presenter.applied.count - applied) drawings in 10 minutes")
        #expect(r.presenter.removed == removed && r.presenter.whole(1) != nil)
        let wakes = Count()
        r.coordinator.wake = { _ in wakes.n += 1 }
        r.os.asleep = [1]
        r.coordinator.willChange(.displaysAsleep)
        for _ in 0..<600 { r.os.now += 1; r.coordinator.tick() }
        #expect(wakes.n == 0, "no look asked for while asleep, from the moment the displays sleep")
    }

    /// The remove flag is forgotten only when macOS says the display was added again or CoreGraphics' active list shows
    /// it again, not when only another list does; and while the displays sleep it is not taken at all.
    @Test func aRemovedDisplayIsForgottenOnlyWhenMacOSShowsItAgain() {
        let (r, _) = judgedRig([a, b])
        r.os.active = [1]
        r.coordinator.displayRemoved(2)
        r.os.list = list([a]); r.coordinator.tick()
        #expect(!r.presenter.drawn(2))
        r.os.list = list([a, b]); r.coordinator.tick()                // ScreenCaptureKit lists it; CoreGraphics does not
        r.os.list = list([a]); r.coordinator.tick()
        #expect(!r.presenter.drawn(2), "still removed")
        r.coordinator.displayAdded(2)                                  // the add flag
        r.os.list = list([a, b]); r.coordinator.tick()
        r.os.list = list([a]); r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil, "added again: kept like any display")
        r.os.list = list([a, b]); r.coordinator.tick()
        r.coordinator.displayRemoved(2)
        r.os.list = list([a]); r.coordinator.tick()
        r.os.active = nil                                              // CoreGraphics' active list has it again
        r.os.list = list([a, b]); r.coordinator.tick()
        r.os.list = list([a]); r.coordinator.tick()
        #expect(r.presenter.whole(2) != nil, "back in the active list: kept like any display")
        // Asleep: a remove flag then is taken as the display sleeping.
        let (q, _) = judgedRig([a, b])
        q.coordinator.willChange(.displaysAsleep)
        q.os.asleep = [1, 2]; q.os.active = [1]
        q.coordinator.displayRemoved(2)
        q.os.list = list([a]); q.os.now += 0.3; q.coordinator.tick()
        #expect(q.presenter.whole(2) != nil, "kept while asleep")
    }

    /// A kept display that comes back with new bounds (another resolution after the wake) is drawn at its new place,
    /// covered whole, by the coordinator itself.
    @Test func aKeptDisplayThatComesBackWithNewBoundsIsCoveredAtItsNewPlace() {
        let (r, _) = judgedRig([a, b])
        r.coordinator.willChange(.displaysAsleep)
        r.os.asleep = [1, 2]
        r.os.list = list([a]); r.os.now += 0.3; r.coordinator.tick()
        let b2 = DisplayDescriptor(id: 2, bounds: CGRect(x: 300, y: 0, width: 400, height: 300))
        r.os.asleep = []; r.os.list = list([a, b2])
        r.coordinator.didChange(.displaysAsleep)
        let plan = r.presenter.last.first { $0.display.id == 2 }
        #expect(plan?.display.bounds == b2.bounds, "at its new place")
        #expect(plan?.wholeDisplay != nil, "covered whole until judged")
        #expect(r.presenter.last.filter { $0.display.id == 2 }.count == 1, "one canvas, not the old one as well")
    }

    /// The window list cannot be read: the lock screen is never seen (`SystemState.lockScreenCovers` says no), so the
    /// canvases are taken off after `lockScreenWait`, never left in front of the password field.
    @Test func anUnreadableWindowListNeverLeavesACanvasInFrontOfTheLockScreen() {
        #expect(!SystemState.lockScreenCovers([CGRect(x: 0, y: 0, width: 300, height: 200)], shields: []))
        let (r, _) = judgedRig([a])
        r.os.state = SystemState(displaysAsleep: false, sessionOnConsole: true, screenLocked: true, lockScreenUp: false)
        r.coordinator.tick()
        r.os.now += CoverCoordinator.lockScreenWait - 0.5; r.coordinator.tick()
        #expect(r.presenter.removed == 0)
        r.os.now += 0.6; r.coordinator.tick()
        #expect(r.presenter.removed > 0)
    }
}

/// What the Testing report hears from the presenter: every update drawn, and nothing drawn once every canvas is taken
/// off (at the lock screen the report said "covered whole" while no canvas was up).
@MainActor @Suite struct WatchedPresenterTests {
    @Test func takingEveryCanvasOffReportsNothingDrawn() {
        let inner = RecordingPresenter()
        let w = WatchedPresenter(inner)
        var drawn: [[CoverPlan]] = [], shown: [Bool] = []
        w.onDrawn = { drawn.append($0) }
        w.onCoversShown = { shown.append($0) }
        let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
        w.apply([.covered(d, because: .displayChanging)])
        #expect(drawn.last?.first?.wholeDisplay == .displayChanging)
        w.removeAll()
        #expect(inner.removed == 1)
        #expect(drawn.last == [], "nothing drawn")
        #expect(shown.last == false)
    }
}
