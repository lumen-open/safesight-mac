// SPDX-License-Identifier: Apache-2.0
// What an entry left unjudged covers on a busy Mac. Something new or changed is covered until judged; what a look only
// judges again (a full re-judge of a still window, a part left for a later look) and has no time for stays as it was,
// shown as judged before, and is judged at a later look. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct CoversUnderLoadTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    func g(_ r: PixelRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.w, height: r.h) }

    /// As on the virtual Mac: a menu bar in front, and a window the size of the display (the Dock's) in front of everything
    /// else, so everything below the menu bar is judged as that window's.
    let menuBar = WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 600, height: 30))
    let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    var windows: [WindowInfo] { [menuBar, dock] }
    /// What is the Dock's to judge: everything below the menu bar.
    let dockArea = PixelRect(x: 0, y: 30, w: 600, h: 370)
    let clock = PixelRect(x: 540, y: 8, w: 40, h: 14)
    let far = CGRect(x: 420, y: 280, width: 120, height: 80)

    /// A judge that judges everything clean, except that while `starved` is true a call over all of the Dock's area leaves
    /// its whole pass and its slices (as 200-point squares) unjudged, as a call given too little leaves them.
    final class Starved: Judging {
        var starved = false
        var faults = false
        var calls: [PixelRect] = []
        let area: PixelRect
        init(area: PixelRect) { self.area = area }
        func judgeArea(_ frame: RGBAImage, context: JudgeContext, within a: PixelRect, budget: Int,
                       progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
            calls.append(a)
            guard starved, a.intersection(area) == area else { return VerdictScript.clean(a) }
            var out = [RegionVerdict(rect: a, display: .cover, reason: .overload, pass: .whole)]
            var y = a.y
            while y < a.maxY {
                var x = a.x
                while x < a.maxX {
                    out.append(RegionVerdict(rect: PixelRect(x: x, y: y, w: min(200, a.maxX - x), h: min(200, a.maxY - y)), display: .cover, reason: .overload, pass: .slice))
                    x += 200
                }
                y += 200
            }
            return FrameVerdict(regions: out, coverWindow: false, strike: false, hot: false, judgements: 0, overloaded: out.count,
                                modelFaults: faults ? 1 : 0)
        }
        func setRule(_ rule: DetectorRule) {}
    }

    /// A settled screen (judged clean at 0 s and 0.1 s), then, 31 s later, the clock ticks: a full re-judge is due, and
    /// the Dock's call over its whole area is starved.
    func settled() -> (DisplayPipeline, Starved, RGBAImage, WindowSnapshot) {
        let judge = Starved(area: dockArea)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: windows, time: 0)
        var img = Fixtures.blank(600, 400)
        Fixtures.paint(&img, PixelRect(x: 40, y: 60, w: 300, h: 200), channel: nil, seed: 2)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [], t: 0.1), snapshot: snap, now: 0.1)
        #expect(plan.items.isEmpty && plan.wholeDisplay == nil, "settled")
        judge.starved = true
        return (p, judge, img, snap)
    }

    func tick(_ img: inout RGBAImage, seed: UInt32) { Fixtures.paint(&img, clock, channel: nil, seed: seed) }

    // MARK: Judged again, not covered

    /// Finding D2: a full re-judge of a still window that runs out of budget covered the whole call area (the virtual
    /// Mac's Dock: everything below the menu bar, for 35 s and 170 s), though every pixel in it was judged and shown
    /// before, unchanged. It now stays as it was, and is judged at the next look.
    @Test func aStillWindowsRejudgeThatRunsOutIsNotCovered() {
        let (p, judge, img0, snap) = settled()
        var img = img0
        tick(&img, seed: 9)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        #expect(!plan.touches(far), "the unchanged window is in sight: \(plan.items.map(\.rect))")
        #expect(p.held.allSatisfy { $0.target != .window(number: dock.number, ownerPID: dock.ownerPID) }, "nothing held over it: \(p.heldLines)")
        #expect(p.dueAgain.contains { $0.contains(g(dockArea)) }, "the whole pass is judged again later: \(p.dueAgain)")
        #expect(p.needsAnotherLook && p.hasLeftOverWork, "another look is wanted")
        // The next look judges it again, over the same area (the same entry), and then nothing is left.
        judge.starved = false; judge.calls = []
        let next = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 31.25), snapshot: snap, now: 31.25)
        #expect(judge.calls.contains { $0.intersection(dockArea) == dockArea }, "judged again over all of it: \(judge.calls)")
        #expect(p.dueAgain.isEmpty && next.items.isEmpty, "nothing left: \(p.dueAgain), \(next.items.map(\.rect))")
    }

    /// The switch (`leavesShownWhenOutOfTime`) off: a full re-judge that runs out covers the whole call area at once, as
    /// before this change.
    @Test func withTheSwitchOffItIsCoveredAtOnceAsBefore() {
        let (p, _, img0, snap) = settled()
        p.leavesShownWhenOutOfTime = false
        var img = img0
        tick(&img, seed: 9)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(g(dockArea), kind: .plain), "covered at once: \(plan.items.map(\.rect))")
        #expect(p.dueAgain.isEmpty, "nothing left to judge again as it was")
    }

    /// Finding D2b: a small window opens on a settled screen just as a full re-judge is due (the first change after 30 s
    /// of rest always is). Its pixels are the Dock's, so the call is over the whole display; the whole pass and the slices
    /// left unjudged covered most of the display. Only the window, the one thing new, is covered now; the slices of
    /// unchanged places, and the rest of the whole pass, are judged again later.
    @Test func aSmallNewWindowIsCoveredWhereItIsNotOverTheDisplay() {
        let (p, _, img0, _) = settled()
        var img = img0
        let small = PixelRect(x: 200, y: 150, w: 100, h: 90)
        Fixtures.paint(&img, small, channel: nil, seed: 11)
        let win = WindowInfo(number: 9, ownerPID: 900, layer: 3, bounds: g(small))
        let snap = WindowSnapshot(windows: [menuBar, dock, win], time: 31)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [small], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(g(small), kind: .plain), "the new window, unjudged, is covered plainly")
        #expect(!plan.touches(far), "the rest of the display, unchanged, is in sight: \(plan.items.map(\.rect))")
        let largest = plan.items.map { $0.rect.width * $0.rect.height }.max() ?? 0
        #expect(largest <= 2 * g(small).width * g(small).height, "covered about the window's size: \(plan.items.map(\.rect))")
    }

    // MARK: Trying to break it: anything changed is covered

    /// A pixel that changed in the Dock's area without the frame saying so is covered, whatever the frame reports.
    @Test func aChangeTheFrameDoesNotReportIsCovered() {
        let (p, _, img0, snap) = settled()
        var img = img0
        tick(&img, seed: 9)
        let hidden = PixelRect(x: 450, y: 300, w: 20, h: 20)
        Fixtures.paint(&img, hidden, channel: nil, seed: 12)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(g(hidden)), "covered: \(plan.items.map(\.rect))")
    }

    /// A frame that reports nothing changed, though a pixel in the Dock's area did, at a full re-judge: covered.
    @Test func aFrameReportingNothingChangedThoughAPixelDidIsCovered() {
        let (p, _, img0, snap) = settled()
        var img = img0
        let hidden = PixelRect(x: 450, y: 300, w: 4, h: 4)
        Fixtures.paint(&img, hidden, channel: nil, seed: 13)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(g(hidden)), "covered: \(plan.items.map(\.rect))")
    }

    /// A change while the whole pass waits to be judged again (between the look that ran out and the next): the next
    /// look, starved again, covers what changed.
    @Test func aChangeWhileItWaitsIsCovered() {
        for reported in [true, false] {
            let (p, _, img0, snap) = settled()
            var img = img0
            tick(&img, seed: 9)
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
            #expect(!p.dueAgain.isEmpty)
            let spot = PixelRect(x: 470, y: 320, w: 30, h: 30)
            Fixtures.paint(&img, spot, channel: nil, seed: 14)
            let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: reported ? [spot] : [], t: 31.25), snapshot: snap, now: 31.25)
            #expect(plan.covers(g(spot)), "covered (reported: \(reported)): \(plan.items.map(\.rect))")
        }
    }

    /// The window list changed (a window in front moved) though no pixel did, as a list read ahead of its frame: where it
    /// stood and where it stands now are covered for the entries left unjudged there.
    @Test func aWindowListThatChangedWithoutThePixelsIsCoveredWhereItChanged() {
        let judge = Starved(area: dockArea)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let note = WindowInfo(number: 7, ownerPID: 700, layer: 30, bounds: CGRect(x: 60, y: 300, width: 80, height: 60), alpha: 0)
        let snap = WindowSnapshot(windows: [note, menuBar, dock], time: 0)
        var img = Fixtures.blank(600, 400)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [], t: 0.1), snapshot: snap, now: 0.1)
        judge.starved = true
        tick(&img, seed: 9)
        let movedNote = WindowInfo(number: 7, ownerPID: 700, layer: 30, bounds: CGRect(x: 300, y: 300, width: 80, height: 60), alpha: 0)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31),
                             snapshot: WindowSnapshot(windows: [movedNote, menuBar, dock], time: 31), now: 31)
        #expect(plan.covers(note.bounds) && plan.covers(movedNote.bounds), "where the list changed is covered: \(plan.items.map(\.rect))")
        #expect(!plan.touches(CGRect(x: 450, y: 60, width: 100, height: 100)), "elsewhere it is as it was: \(plan.items.map(\.rect))")
    }

    /// A model failure is a fault: what it left unjudged is covered, unchanged or not.
    @Test func aModelFailureIsCoveredAsBefore() {
        let (p, judge, img0, snap) = settled()
        judge.faults = true
        var img = img0
        tick(&img, seed: 9)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(far, kind: .plain), "covered: \(plan.items.map(\.rect))")
    }

    /// It waits as judged before while nothing there changes (up to `KEPT_WHILE_JUDGED_AGAIN`, below), and a change there
    /// is covered in that same look, reported or not. (Until the sixth live run it waited `JUDGING_STALL` at most and the whole call area was covered
    /// after: on the virtual Mac, everything below the menu bar, while the budget stayed short. Rewritten for that change;
    /// what changes is held to the same rule as before at every look, however long the rest has waited.)
    @Test func itWaitsAsJudgedForAsLongAsNothingThereChanges() {
        for reported in [true, false] {
            let (p, _, img0, snap) = settled()
            var img = img0
            tick(&img, seed: 9)
            var plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
            var t = 31.0, touched = false
            while t < 31 + 3 * Register.JUDGING_STALL {
                t += 0.25
                plan = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
                touched = touched || plan.touches(far)
            }
            #expect(!touched, "shown as judged before, unchanged, for three times the old limit")
            let spot = PixelRect(x: 450, y: 300, w: 20, h: 20)
            Fixtures.paint(&img, spot, channel: nil, seed: 21)
            for k in 1...8 {
                t += 0.25
                plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: k == 1 && reported ? [spot] : [], t: t), snapshot: snap, now: t)
                #expect(plan.covers(g(spot)), "the change is covered from its first look on (reported: \(reported), look \(k))")
            }
        }
    }

    /// It waits at most `KEPT_WHILE_JUDGED_AGAIN`: a window whose re-judge keeps running out is covered from then on, as
    /// before. (`JUDGING_STALL`, 5 s, until the sixth live run; the bound itself is as strict as it was.)
    @Test func itWaitsNoLongerThanTheKeepLimit() {
        let (p, _, img0, snap) = settled()
        var img = img0
        tick(&img, seed: 9)
        var plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        var t = 31.0
        while t < 31 + Register.KEPT_WHILE_JUDGED_AGAIN + 1 && !plan.touches(far) {
            t += 0.25
            plan = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
        }
        #expect(plan.covers(far), "covered once it has waited past KEPT_WHILE_JUDGED_AGAIN (at \(t - 31) s)")
        #expect(t - 31 >= Register.KEPT_WHILE_JUDGED_AGAIN - 0.26, "and not before: \(t - 31) s")
    }

    /// With no budget at all and the clock ticking each second, what waits to be judged again stays the same few parts:
    /// no part held in another, and no more of them as the looks go on. (They came back at every look: 64 rectangles became
    /// 364 in 30 s, and each was split by window and compared pixel by pixel at every look.)
    @Test func partsWaitingToBeJudgedAgainDoNotPileUp() {
        let (p, _, img0, snap) = settled()
        var img = img0
        p.bucket.spend(1_000_000); p.setBudgetShare(0)
        p.lastFullPass = -1000
        var t = 31.0, counts: [Int] = []
        while t < 31 + Register.KEPT_WHILE_JUDGED_AGAIN - 2 {
            let second = t.truncatingRemainder(dividingBy: 1) == 0
            if second { tick(&img, seed: UInt32(t)) }
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: second ? [clock] : [], t: t), snapshot: snap, now: t)
            counts.append(p.dueAgain.count)
            let due = p.dueAgain
            #expect(!due.indices.contains { i in due.indices.contains { j in i != j && due[j].insetBy(dx: -0.01, dy: -0.01).contains(due[i]) } },
                    "no part waits inside another: \(due)")
            t += 0.25
        }
        let early = counts.prefix(8).max() ?? 0
        #expect((counts.max() ?? 0) <= max(early, 1) + 2, "parts waiting: \(early) in the first 2 s, \(counts.max() ?? 0) at most")
    }

    /// Anything held covered stays covered: an entry left unjudged over a held cover is never "shown as judged before".
    @Test func whatWasCoveredIsNeverTreatedAsShown() {
        let (p, _, img0, snap) = settled()
        let t = JudgeTarget.window(number: dock.number, ownerPID: dock.ownerPID)
        let spot = CGRect(x: 420, y: 280, width: 60, height: 40)
        p.held.append(DisplayPipeline.Held(target: t, rel: spot, whole: false, kind: .plain, clean: 0, everFlagged: true))
        var img = img0
        tick(&img, seed: 9)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: 31), snapshot: snap, now: 31)
        #expect(plan.covers(spot, kind: .plain), "still covered")
        #expect(p.held.contains { $0.target == t && $0.rel.contains(spot) }, "and still held: \(p.heldLines)")
    }

    // MARK: The cost of a judgement

    /// A call over a large area that made few judgements costs mostly what any call over that area costs (finding pictures,
    /// working out keys). It no longer makes a judgement look dear: on the virtual Mac one background check over the
    /// whole display took the estimate from 7 to 53 ms, and every call for a minute after was given a fifth of what it
    /// had time for.
    @Test func aDearCallWithFewJudgementsDoesNotMakeJudgementsLookDear() {
        let p = DisplayPipeline(display: d, judger: VerdictScript { VerdictScript.clean($0) }, budgetShare: 1e6, ignoredPIDs: [])
        p.msPerJudgement = 8
        var v = VerdictScript.clean(dockArea)
        v.judgements = 2; v.overheadMs = 290
        p.noteCallCost(306, v)
        #expect(p.msPerJudgement < 9, "\(p.msPerJudgement)")
        // Without a measure of the overhead, the whole call counts, as before.
        v.overheadMs = 0
        p.noteCallCost(306, v)
        #expect(p.msPerJudgement > 40)
    }
}

/// Each condition under which an entry left unjudged never leaves anything as it was, tested where only it decides.
@Suite struct CoversUnderLoadConditionTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    func g(_ r: PixelRect) -> CGRect { CGRect(x: r.x, y: r.y, width: r.w, height: r.h) }
    let menuBar = WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 600, height: 30))
    let clock = PixelRect(x: 540, y: 8, w: 40, h: 14)

    /// Judges everything clean, except that while `active`, a call whose area holds one of `leave` leaves it unjudged,
    /// and a call whose area holds `wholeOver` leaves its whole pass unjudged.
    final class Leaves: Judging {
        var active = false
        var leave: [PixelRect] = []
        var wholeOver: PixelRect?
        func judgeArea(_ frame: RGBAImage, context: JudgeContext, within a: PixelRect, budget: Int,
                       progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
            var v = VerdictScript.clean(a)
            guard active else { return v }
            var out: [RegionVerdict] = []
            if let w = wholeOver, a.intersection(w) == w { out.append(RegionVerdict(rect: a, display: .cover, reason: .overload, pass: .whole)) }
            // An entry may reach past its call's area (a thin strip's whole pass is grown with the pixels around it).
            for r in leave where a.intersection(r) != nil { out.append(RegionVerdict(rect: r, display: .contain, reason: .overload, pass: .region)) }
            guard !out.isEmpty else { return v }
            v.regions = out; v.overloaded = out.count; v.judgements = 0
            return v
        }
        func setRule(_ rule: DetectorRule) {}
    }

    /// A screen with `windows`, judged clean at 0 s and 0.1 s.
    func settled(_ windows: [WindowInfo]) -> (DisplayPipeline, Leaves, RGBAImage) {
        let judge = Leaves()
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: windows, time: 0)
        var img = Fixtures.blank(600, 400)
        Fixtures.paint(&img, PixelRect(x: 40, y: 60, w: 300, h: 200), channel: nil, seed: 2)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [], t: 0.1), snapshot: snap, now: 0.1)
        return (p, judge, img)
    }

    /// A look 31 s later, when the clock ticks: a full re-judge is due.
    func tick(_ p: DisplayPipeline, _ img: inout RGBAImage, _ windows: [WindowInfo], at t: Double = 31) -> CoverPlan {
        Fixtures.paint(&img, clock, channel: nil, seed: UInt32(t * 10))
        return p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [clock], t: t), snapshot: WindowSnapshot(windows: windows, time: t), now: t)
    }

    /// A whole-window cover leaves its window's control band in sight, so an entry left unjudged in the band is covered,
    /// though the band lies inside the window's bounds (where the cover is held) and its pixels did not change. Guards the
    /// held covers in the "never left as it was" list, and that only region covers count as hiding what is under them.
    @Test func anEntryLeftUnjudgedInTheControlBandOfACoveredWindowIsCovered() {
        let win = WindowInfo(number: 5, ownerPID: 500, layer: 0, bounds: CGRect(x: 100, y: 60, width: 300, height: 240))
        let windows = [menuBar, win]
        let (p, judge, img0) = settled(windows)
        let t = JudgeTarget.window(number: win.number, ownerPID: win.ownerPID)
        p.held.append(DisplayPipeline.Held(target: t, rel: .null, whole: true, kind: .plain, clean: 0, everFlagged: true))
        var img = img0
        // One look draws the whole-window cover, its control band left in sight.
        var plan = tick(p, &img, windows, at: 1)
        let band = CGRect(x: 120, y: 70, width: 60, height: 40)
        #expect(!plan.touches(band), "the control band is in sight: \(plan.items.map(\.rect))")
        judge.active = true
        // An entry reaching from above the window (shown, unchanged) into its band: the band is still covered. (Under the
        // window's whole cover only if the cover's drawn rectangles, not its bounds, decide what is hidden.)
        judge.leave = [PixelRect(x: 120, y: 30, w: 60, h: 80)]
        plan = tick(p, &img, windows)
        #expect(plan.covers(band), "the entry left unjudged in the band is covered: \(plan.items.map(\.rect))")
    }

    /// Anything the last plan drew over was not in sight: an entry left unjudged there is covered, even where nothing is
    /// held, nothing is left over and no pixel changed (an early plan's reach ahead of a scrolled cover, say).
    @Test func whatTheLastPlanDrewOverIsNeverLeftAsItWas() {
        let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let windows = [menuBar, dock]
        let (p, judge, img0) = settled(windows)
        let spot = CGRect(x: 420, y: 280, width: 60, height: 40)
        p.lastDrawn.append(CoverItem(rect: spot, kind: .plain, source: .window(number: dock.number, ownerPID: dock.ownerPID)))
        judge.active = true
        judge.wholeOver = PixelRect(x: 0, y: 30, w: 600, h: 370)
        var img = img0
        let plan = tick(p, &img, windows)
        #expect(plan.covers(spot), "covered: \(plan.items.map(\.rect))")
        #expect(!plan.touches(CGRect(x: 60, y: 300, width: 100, height: 60)), "elsewhere as it was: \(plan.items.map(\.rect))")
    }

    /// After a plan that covered the whole display (a window above the covers), nothing was in sight: an entry left
    /// unjudged is covered everywhere it holds, far from that window too.
    @Test func afterAWholeDisplayCoverNothingIsLeftAsItWas() {
        let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let windows = [menuBar, dock]
        let (p, judge, img0) = settled(windows)
        let t = JudgeTarget.window(number: dock.number, ownerPID: dock.ownerPID)
        let flagged = CGRect(x: 40, y: 320, width: 40, height: 40)
        p.held.append(DisplayPipeline.Held(target: t, rel: flagged, whole: false, kind: .plain, clean: 0, everFlagged: true))
        let above = WindowInfo(number: 8, ownerPID: 800, layer: CoverLevel.canvas + 10, bounds: CGRect(x: 30, y: 310, width: 60, height: 60))
        var img = img0
        let whole = tick(p, &img, windows + [above], at: 1)
        #expect(whole.wholeDisplay == .windowAboveCovers, "the whole display was covered")
        judge.active = true
        judge.wholeOver = PixelRect(x: 0, y: 30, w: 600, h: 370)
        let far = CGRect(x: 420, y: 100, width: 100, height: 80)
        let plan = tick(p, &img, windows)
        #expect(plan.covers(far), "covered, far from the window that went: \(plan.items.map(\.rect))")
    }
}

/// A call's own cost (the finder over a full window's change, about 150 to 220 ms) no longer counts in what one judgement
/// costs, so a call may run past the time limit by that cost. New pixels are still blurred first as soon as the finder
/// has found them, before any judging, as before.
@Suite struct OverheadAndCoverFirstTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))

    /// Spends `overheadMs` (the finder) before saying what it found, then 10 ms a judgement; every picture is clean.
    final class Slow: Judging {
        var clockNs: UInt64 = 1_000_000_000
        let overheadMs: Double
        let reportsOverhead: Bool
        var pictures: [PixelRect] = []
        init(overheadMs: Double, reportsOverhead: Bool) { self.overheadMs = overheadMs; self.reportsOverhead = reportsOverhead }
        func judgeArea(_ frame: RGBAImage, context: JudgeContext, within a: PixelRect, budget: Int,
                       progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
            clockNs += UInt64(overheadMs * 1_000_000)
            let inside = pictures.filter { a.intersection($0) == $0 }
            progress?(.found(pending: inside, coveredByCache: [], estimatedMs: Double(inside.count) * 20))
            let n = min(budget, inside.count * 2)
            clockNs += UInt64(Double(n) * 10 * 1_000_000)
            var v = VerdictScript.clean(a)
            v.regions += inside.map { RegionVerdict(rect: $0, display: .clear, reason: .judgedClean, pass: .region) }
            v.judgements = max(1, n)
            v.overheadMs = reportsOverhead ? overheadMs : 0
            return v
        }
        func setRule(_ rule: DetectorRule) {}
    }

    /// When, from the start of the look, the first plan covering `pic` was handed out (milliseconds of the judge's clock).
    func firstBlur(reportsOverhead: Bool) -> [Double] {
        let judge = Slow(overheadMs: 300, reportsOverhead: reportsOverhead)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: 250)
        p.clock = { [unowned judge] in judge.clockNs }
        let snap = Fixtures.oneWindow(d.bounds)
        var img = Fixtures.blank(600, 400)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var out: [Double] = []
        for k in 1...4 {
            let pic = PixelRect(x: 40 + 120 * k, y: 100, w: 80, h: 80)
            Fixtures.paint(&img, pic, channel: nil, seed: UInt32(20 + k))
            judge.pictures = [pic]
            let start = judge.clockNs
            var at: Double?
            let g = CGRect(x: pic.x, y: pic.y, width: pic.w, height: pic.h)
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [pic], t: Double(k)), snapshot: snap, now: Double(k)) { plan in
                if at == nil, plan.covers(g) { at = Double(judge.clockNs - start) / 1_000_000 }
            }
            out.append(at ?? .infinity)
        }
        return out
    }

    @Test func newPicturesAreBlurredAsSoonAsFoundWhateverACallCosts() {
        let honest = firstBlur(reportsOverhead: true)
        let before = firstBlur(reportsOverhead: false)
        #expect(honest.allSatisfy { $0 <= 300 + 1 }, "blurred as soon as found, before judging: \(honest) ms")
        #expect(honest.allSatisfy { $0 <= Register.TIME_TO_COVER * 1000 }, "within TIME_TO_COVER: \(honest)")
        #expect(zip(honest, before).allSatisfy { $0 <= $1 }, "no later than with the call's cost counted in: \(honest) against \(before)")
    }
}

/// How the pieces an entry must cover are put together, and covers already held over part of it.
@Suite struct CoverPiecesTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    let c = CoversUnderLoadConditionTests()

    /// Joining the blocks never adds area and never loses any: every pixel of the result is in a block, every pixel of a
    /// block is in exactly one rectangle of the result.
    @Test func joiningPiecesAddsNoArea() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var blocks: Set<PixelRect> = []
            for _ in 0..<Int.random(in: 1...40, using: &rng) {
                blocks.insert(PixelRect(x: 32 * Int.random(in: 0..<12, using: &rng), y: 32 * Int.random(in: 0..<8, using: &rng), w: 32, h: 32))
            }
            let out = DisplayPipeline.coalesce(Array(blocks))
            var count: [Int: Int] = [:]
            for r in out { for y in stride(from: r.y, to: r.maxY, by: 32) { for x in stride(from: r.x, to: r.maxX, by: 32) { count[y * 1000 + x, default: 0] += 1 } } }
            #expect(out.reduce(0) { $0 + $1.area } == blocks.count * 32 * 32, "no area added")
            #expect(Set(count.keys) == Set(blocks.map { $0.y * 1000 + $0.x }) && count.values.allSatisfy { $0 == 1 }, "the same blocks, once each")
        }
    }

    /// Two changes far apart under one entry left unjudged: each is covered, and what lies between them is not (the
    /// pieces were joined by bounding box before, which covered it).
    @Test func twoChangesFarApartAreCoveredApart() {
        let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let windows = [c.menuBar, dock]
        let (p, judge, img0) = c.settled(windows)
        judge.active = true
        judge.wholeOver = PixelRect(x: 0, y: 30, w: 600, h: 370)
        var img = img0
        let a = PixelRect(x: 64, y: 64, w: 32, h: 32), b = PixelRect(x: 480, y: 320, w: 32, h: 32)
        Fixtures.paint(&img, a, channel: nil, seed: 31); Fixtures.paint(&img, b, channel: nil, seed: 32)
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [a, b], t: 31), snapshot: WindowSnapshot(windows: windows, time: 31), now: 31)
        #expect(plan.covers(c.g(a)) && plan.covers(c.g(b)), "both changes covered: \(plan.items.map(\.rect))")
        #expect(!plan.touches(CGRect(x: 200, y: 160, width: 160, height: 100)), "not what lies between: \(plan.items.map(\.rect))")
    }

    /// A region cover held over part of an entry left unjudged hides that part: no second cover is made there, and the held
    /// cover stays until its own clean rounds. One due to lift (three clean rounds, its fourth in this look) does not lift in
    /// the look that left an entry over it unjudged: that round is not clean. It lifts at the next look, once the entry left
    /// over has been judged.
    @Test func aHeldCoverHidesItsPartAndLiftsOnlyOnItsOwnRounds() {
        let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let windows = [c.menuBar, dock]
        for lastRound in [false, true] {
            let (p, judge, img0) = c.settled(windows)
            let t = JudgeTarget.window(number: dock.number, ownerPID: dock.ownerPID)
            let spot = CGRect(x: 416, y: 288, width: 64, height: 64)
            p.held.append(DisplayPipeline.Held(target: t, rel: spot, whole: false, kind: .plain, clean: 0))
            var img = img0
            // One look draws it (and gives it a clean round); then it has three, or none.
            _ = c.tick(p, &img, windows, at: 1)
            guard let i = p.held.firstIndex(where: { $0.target == t && $0.rel == spot }) else { Issue.record("the cover was drawn and kept"); continue }
            p.held[i].clean = lastRound ? 3 : 0; p.held[i].round = []
            judge.active = true
            judge.wholeOver = PixelRect(x: 0, y: 30, w: 600, h: 370)
            let before = p.held.count
            let plan = c.tick(p, &img, windows)
            let over = p.held.filter { $0.target == t && $0.rel.intersects(spot.insetBy(dx: 1, dy: 1)) }
            if lastRound {
                #expect(plan.covers(spot), "not lifted in the look that left an entry over it unjudged: \(p.heldLines)")
                #expect(over.count == 1, "and no second cover over it: \(p.heldLines)")
                judge.active = false
                let next = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 31.25),
                                     snapshot: WindowSnapshot(windows: windows, time: 31.25), now: 31.25)
                #expect(p.dueAgain.isEmpty, "the entry left over was judged: \(p.dueAgain)")
                #expect(!next.touches(spot), "then it lifts: \(p.heldLines)")
            } else {
                #expect(plan.covers(spot), "still covered: \(plan.items.map(\.rect))")
                #expect(over.count == 1 && p.held.count <= before, "by the held cover alone, no second cover over it: \(p.heldLines)")
            }
            #expect(!plan.touches(CGRect(x: 60, y: 300, width: 100, height: 60)), "elsewhere as it was")
        }
    }
}

/// Round-2 review: the password prompt, an entry with nothing of it in sight, and joining pieces without added area.
@Suite struct CoversUnderLoadReviewTests {
    let c = CoversUnderLoadConditionTests()
    var d: DisplayDescriptor { c.d }

    /// A prompt in sight (judged, its hole open, nothing drawn around it) changes by 45% of its area; its call then has
    /// some budget and runs out (half of it judged clean, the rest left unjudged). The whole prompt is covered until it is
    /// judged again whole (KNOWN-GAPS: "the whole prompt is covered until it's checked again"), as with the switch off:
    /// not only its changed blocks.
    @Test func aPromptChangedByMoreThanAQuarterIsCoveredWholeWhenItsCallRunsOut() {
        for keep in [true, false] {
            let t = PasswordPromptTests()
            let judge = PerWindowScript()
            let p = t.pipeline(judge)
            p.leavesShownWhenOutOfTime = keep
            let snap = WindowSnapshot(windows: [t.prompt(), t.app], time: 0)
            _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: t.d, scale: 1, t: 0), snapshot: snap, now: 0)
            let before = p.process(t.touched(1, t: 0.1), snapshot: snap, now: 0.1)
            #expect(before.promptHoles == [t.promptRect], "the prompt is judged and in sight: \(before.promptHoles)")
            judge.partial = [JudgeTarget.window(number: 50, ownerPID: 900).contextID]
            var img = Fixtures.blank(600, 400)
            img.pixels[(399 * 600 + 599) * 4] = 2
            let change = PixelRect(x: 210, y: 130, w: 120, h: 120)   // 45% of the prompt
            Fixtures.paint(&img, change, channel: nil, seed: 4)
            let plan = p.process(Fixtures.frame(img, display: t.d, scale: 1, dirty: [change, PixelRect(x: 592, y: 392, w: 8, h: 8)], t: 0.2),
                                 snapshot: snap, now: 0.2)
            let unchanged = CGRect(x: 340, y: 130, width: 56, height: 140)
            #expect(t.fullyCovered(plan, unchanged), "the unchanged part left unjudged is covered (switch \(keep ? "on" : "off")): \(plan.items.map(\.rect))")
        }
    }

    /// An entry left unjudged with nothing of it in sight as judged before (half of it under a cover already held, the
    /// other half changed) is covered whole and left over as before, not cut to its changed half and judged again later.
    @Test func anEntryWithNothingInSightIsCoveredWholeAndLeftOver() {
        let dock = WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
        let windows = [c.menuBar, dock]
        let (p, judge, img0) = c.settled(windows)
        let t = JudgeTarget.window(number: dock.number, ownerPID: dock.ownerPID)
        let entry = PixelRect(x: 64, y: 96, w: 128, h: 96)
        let heldHalf = CGRect(x: 64, y: 96, width: 64, height: 96)
        p.held.append(DisplayPipeline.Held(target: t, rel: heldHalf, whole: false, kind: .plain, clean: 0, everFlagged: true))
        var img = img0
        _ = c.tick(p, &img, windows, at: 1)   // draws the held cover
        let changed = PixelRect(x: 128, y: 96, w: 64, h: 96)
        Fixtures.paint(&img, changed, channel: nil, seed: 41)
        judge.active = true
        judge.leave = [entry]
        let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [changed], t: 2), snapshot: WindowSnapshot(windows: windows, time: 2), now: 2)
        #expect(plan.covers(c.g(entry)), "covered: \(plan.items.map(\.rect))")
        #expect(p.pending.contains { $0.intersects(c.g(changed)) }, "left over, as before: \(p.pending)")
        #expect(!p.dueAgain.contains { $0.intersects(c.g(entry).insetBy(dx: 1, dy: 1)) }, "not judged again as it was: \(p.dueAgain)")
    }

    /// Blocks that must be covered and touch (an L of three, and two touching only at a corner) but whose bounding box is
    /// larger than they are: what is covered is exactly those blocks, not the box around them. (Changed areas a frame reports
    /// are merged into boxes before this, by `DirtyRegions.prepare`; here the blocks are ones the last plan drew over, which
    /// are not.)
    @Test func touchingBlocksCoverOnlyThemselves() {
        let l = [PixelRect(x: 96, y: 96, w: 32, h: 32), PixelRect(x: 128, y: 96, w: 32, h: 32), PixelRect(x: 96, y: 128, w: 32, h: 32)]
        let diagonal = [PixelRect(x: 224, y: 160, w: 32, h: 32), PixelRect(x: 256, y: 192, w: 32, h: 32)]
        for blocks in [l, diagonal] {
            // The join alone.
            let joined = DisplayPipeline.coalesce(blocks)
            #expect(joined.reduce(0) { $0 + $1.area } == blocks.count * 32 * 32, "joined without added area: \(joined)")
            // Through a look.
            let windows = [c.menuBar, WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))]
            let (p, judge, img0) = c.settled(windows)
            var img = img0
            let t = JudgeTarget.window(number: 3, ownerPID: 860)
            p.lastDrawn += blocks.map { CoverItem(rect: c.g($0), kind: .plain, source: t) }
            judge.active = true
            judge.leave = [PixelRect(x: 64, y: 64, w: 256, h: 192)]
            _ = c.tick(p, &img, windows)   // a full re-judge: the Dock's call reaches the entry
            let made = p.held.filter { $0.fromOverload }.map(\.rel)
            let area = made.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
            #expect(abs(area - CGFloat(blocks.count * 32 * 32)) < 1, "covered exactly those blocks: \(made) (\(area))")
        }
    }

    /// Two changed blocks at opposite corners of one entry left unjudged, the rest of it unchanged and in sight: what is
    /// covered of it is exactly the two blocks, not the box around them.
    @Test func twoBlocksAtOppositeCornersOfAnEntryCoverOnlyThemselves() {
        let windows = [c.menuBar, WindowInfo(number: 3, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))]
        let (p, judge, img0) = c.settled(windows)
        var img = img0
        let entry = PixelRect(x: 64, y: 64, w: 256, h: 192)
        let a = PixelRect(x: 64, y: 64, w: 32, h: 32), b = PixelRect(x: 288, y: 224, w: 32, h: 32)
        Fixtures.paint(&img, a, channel: nil, seed: 51); Fixtures.paint(&img, b, channel: nil, seed: 52)
        judge.active = true
        judge.leave = [entry]
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [a, b], t: 2), snapshot: WindowSnapshot(windows: windows, time: 2), now: 2)
        let made = p.held.filter { $0.fromOverload }.map(\.rel)
        let area = made.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
        #expect(abs(area - 2 * 32 * 32) < 1, "covered exactly the two blocks: \(made) (\(area))")
    }
}
