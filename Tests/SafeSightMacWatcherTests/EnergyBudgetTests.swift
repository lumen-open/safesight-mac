// SPDX-License-Identifier: Apache-2.0
// The energy budget (SafeSightMacWatcher/Energy.swift, docs/ENERGY.md), on the real cover layer with a fake judge that keeps
// the detector's order of work and costs (`CostJudge`). Time is simulated; synthetic rectangles only.
//
// - A settled still screen judges nothing and asks for no look.
// - While a still screen settles, judgements stay within the budget, in every energy mode.
// - Saving energy only makes the looks rarer: the same four clean rounds before a cover lifts, a flag stays covered, and
//   new pictures left over are looked at every tick.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct EnergyBudgetTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    var menuBar: WindowInfo { WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 600, height: 30)) }
    var desktop: WindowInfo { WindowInfo(number: 1, ownerPID: 500, layer: 0, bounds: CGRect(x: 0, y: 30, width: 600, height: 370)) }

    struct Run { var settledAt: Double?; var judgements: Int; var looks: Int; var judgementsWhenSettled: Int; var plans: [CoverPlan] }

    /// One complete frame at t = 0, then a look every `mode.lookEvery` while the pipeline wants one (as the watcher asks),
    /// (every tick while new pictures are left over), for `seconds`; and after it settles, a "nothing changed" frame every tick anyway (as if the capture sent them).
    func still(_ p: DisplayPipeline, _ judge: CostJudge, _ snap: WindowSnapshot, mode: EnergyMode, seconds: Double) -> Run {
        // The fake judge's clock times the looks, as in StillScreenSettlesTests: the same on any machine.
        p.clock = { [unowned judge] in judge.clockNs }
        // The app tells each pipeline its energy mode (`WatcherController.setEnergy`).
        p.energyMode = mode
        var plans = [p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)]
        var t = 0.0, lastLook = 0.0, looks = 0, settledAt: Double?, judgedThen = 0
        let counted = { judge.judgedCount.values.reduce(0, +) }
        while t < seconds {
            t += Register.TICK
            let calm = plans.last!.wholeDisplay == nil && plans.last!.items.isEmpty
            if settledAt == nil, calm, !p.needsAnotherLook { settledAt = t; judgedThen = counted() }
            if settledAt != nil {
                plans.append(p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t))
                continue
            }
            // The app's own pace (`LookPace`, what `WatcherController.askForLooks` runs: every tick while `looksEveryTick`).
            let due = LookPace.due(now: t, mode: mode, wants: p.needsAnotherLook ? [d.id] : [], leftOver: p.looksEveryTick ? [d.id] : [],
                                   lastAt: [d.id: lastLook], busy: [], waiting: [], holding: false)
            guard !due.offered.isEmpty else { continue }
            lastLook = t; looks += 1
            plans.append(p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t))
        }
        return Run(settledAt: settledAt, judgements: settledAt == nil ? counted() : judgedThen, looks: looks,
                   judgementsWhenSettled: counted() - judgedThen, plans: plans)
    }

    func desktopRun(_ mode: EnergyMode, seconds: Double = 600, flagged: Set<PixelRect> = []) -> (Run, CostJudge, DisplayPipeline) {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370)), wholeCost: StillScreenSettlesTests.wholeCost)
        judge.flagged = flagged
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let run = still(p, judge, WindowSnapshot(windows: [desktop, menuBar], time: 0), mode: mode, seconds: seconds)
        return (run, judge, p)
    }

    @Test func theModeFollowsWhatMacOSSays() {
        #expect(EnergyMode.from(onBattery: false, lowPowerMode: false, thermal: .nominal) == .full)
        #expect(EnergyMode.from(onBattery: false, lowPowerMode: false, thermal: .fair) == .full)
        #expect(EnergyMode.from(onBattery: true, lowPowerMode: false, thermal: .nominal) == .battery)
        #expect(EnergyMode.from(onBattery: false, lowPowerMode: true, thermal: .nominal) == .low)
        #expect(EnergyMode.from(onBattery: true, lowPowerMode: false, thermal: .serious) == .low)
        #expect(EnergyMode.from(onBattery: false, lowPowerMode: false, thermal: .critical) == .low)
        // Saving only ever makes the looks rarer, never more frequent.
        #expect(EnergyMode.battery.lookEvery >= EnergyMode.full.lookEvery)
        #expect(EnergyMode.low.lookEvery >= EnergyMode.battery.lookEvery)
        for m in EnergyMode.allCases { #expect(m.lookEvery >= Register.TICK) }
    }

    @Test(arguments: EnergyMode.allCases)
    func aSettledStillScreenJudgesNothingAndAsksForNoLook(_ mode: EnergyMode) {
        let (run, _, p) = desktopRun(mode, seconds: mode == .full ? 360 : 900)
        #expect(run.settledAt != nil, "settles in \(mode)")
        #expect(run.judgementsWhenSettled <= EnergyBudget.SETTLED_JUDGEMENTS_PER_MINUTE, "judged \(run.judgementsWhenSettled) at rest")
        #expect(!p.needsAnotherLook)
    }

    @Test(arguments: EnergyMode.allCases)
    func settlingStaysWithinTheJudgementBudget(_ mode: EnergyMode) {
        let (run, _, _) = desktopRun(mode, seconds: 900)
        let at = try! #require(run.settledAt)
        // Judgements over the whole settling, against the mode's rate for that long, plus the bucket's first burst.
        let allowed = EnergyBudget.settlingJudgements(seconds: at, mode: mode)
        #expect(Double(run.judgements) <= allowed, "\(run.judgements) judgements in \(at) s, budget \(allowed)")
        // Looks: at most one a tick, and far fewer than that once only covers wait to lift.
        #expect(Double(run.looks) <= at / Register.TICK + 1)
    }

    @Test func savingEnergySettlesLaterNeverSooner() {
        let full = desktopRun(.full, seconds: 900).0, battery = desktopRun(.battery, seconds: 900).0, low = desktopRun(.low, seconds: 900).0
        let f = try! #require(full.settledAt), b = try! #require(battery.settledAt), l = try! #require(low.settledAt)
        #expect(b >= f && l >= b, "full \(f) s, battery \(b) s, low \(l) s")
        #expect(l <= EnergyBudget.settleWithin(.low))
    }

    /// The same evidence in every mode: every picture judged clean four times before the screen is clear.
    @Test(arguments: [EnergyMode.battery, .low])
    func aCoverNeedsTheSameFourCleanRoundsWhenSaving(_ mode: EnergyMode) {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), side: 8, step: 15), blindCalls: 1)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let run = still(p, judge, Fixtures.oneWindow(d.bounds), mode: mode, seconds: 1500)
        let at = try! #require(run.settledAt)
        let least = (Double(4 * 2 * judge.entries.count) - Register.JUDGEMENT_BURST) / Register.JUDGEMENT_BUDGET
        // (Roughly: judging left over from the first frame's new pictures runs at the full rate.)
        #expect(at >= least * 0.8, "not before four whole rounds at the mode's rate: \(at) s against \(least) s")
        #expect(judge.judgedCount.values.allSatisfy { $0 >= Register.VIDEO_VOTE })
    }

    @Test func aFlaggedPictureStaysCoveredInLowPower() {
        let bad = StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370))[40].rect
        let (run, _, p) = desktopRun(.low, seconds: 600, flagged: [bad])
        let g = CGRect(x: bad.x, y: bad.y, width: bad.w, height: bad.h)
        let first = try! #require(run.plans.firstIndex { $0.covers(g, kind: .plain) })
        #expect(run.plans[first...].allSatisfy { $0.covers(g, kind: .plain) }, "never lifted once flagged")
        #expect(p.needsAnotherLook)
    }

    /// Work left over from new pictures is new content waiting (blurred meanwhile): the watcher looks every tick for it in
    /// every mode, and slows down only once nothing is left but covers waiting to lift.
    @Test func newPicturesLeftOverAreLookedAtEveryTick() {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370)), wholeCost: StillScreenSettlesTests.wholeCost)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        p.pending = [CGRect(x: 10, y: 40, width: 50, height: 50)]
        #expect(p.hasLeftOverWork)
        p.pending = []; p.dueAgain = []
        #expect(!p.hasLeftOverWork)
        #expect(p.needsAnotherLook, "covers still wait to lift: looked at every `lookEvery`")
    }

    /// Fewer, larger looks while only covers wait to lift, when saving energy: each look's fixed cost (the window split,
    /// finding pictures, hashing) is paid less often for the same judgements. At full power the looks come every tick while
    /// covers that can lift wait (`looksEveryTick`, since the sixth live run: a look a second judged only what one look's
    /// time allows, and the virtual Mac's covers took minutes longer to lift), never more than one a tick. (Rewritten from
    /// the full-power case for that change; the saving modes are held to the old bound.)
    @Test(arguments: [EnergyMode.battery, .low]) func lookingLessOftenWhileOnlyCoversWait(_ mode: EnergyMode) {
        #expect(EnergyMode.full.lookEvery == 1)
        let (run, _, _) = desktopRun(mode, seconds: 900)
        let at = try! #require(run.settledAt)
        #expect(Double(run.looks) <= at / Register.TICK / 2 + 1, "\(run.looks) looks in \(at) s")
    }

    @Test func atFullPowerTheLooksComeEveryTickWhileCoversCanLiftAndNoFaster() {
        let (run, _, _) = desktopRun(.full, seconds: 900)
        let at = try! #require(run.settledAt)
        #expect(Double(run.looks) <= at / Register.TICK + 1, "\(run.looks) looks in \(at) s")
        #expect(Double(run.looks) >= at / Register.TICK / 2, "every tick while covers lift: \(run.looks) looks in \(at) s")
    }

    /// The faster budget (`settlingBoost`) at full power only, never faster than that, and the looks every tick with it.
    @Test(arguments: EnergyMode.allCases) func theBudgetComesInNoFasterThanTheBoost(_ mode: EnergyMode) {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370)), wholeCost: StillScreenSettlesTests.wholeCost)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        p.clock = { [unowned judge] in judge.clockNs }
        p.energyMode = mode
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var boosted = 0, t = 0.0
        let counted = { judge.judgedCount.values.reduce(0, +) }
        var perSecond: [Int] = [], lastCount = counted()
        while t < 60 {
            t += Register.TICK
            _ = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
            #expect(p.bucket.rate <= Register.JUDGEMENT_BUDGET * DisplayPipeline.settlingBoost + 1e-9)
            if p.bucket.rate > Register.JUDGEMENT_BUDGET + 1e-9 {
                boosted += 1
                #expect(mode == .full, "faster only at full power")
                #expect(p.looksEveryTick, "and looked at every tick meanwhile")
            }
            if mode != .full { #expect(p.looksEveryTick == p.hasLeftOverWork, "saving energy: every tick only for work left over") }
            if t.truncatingRemainder(dividingBy: 1) == 0 { perSecond.append(counted() - lastCount); lastCount = counted() }
        }
        if mode == .full { #expect(boosted > 0, "faster while the desktop's covers lift") }
        // After the bucket's first burst, no ten seconds judge more than the faster rate brings in.
        let rate = Register.JUDGEMENT_BUDGET * (mode == .full ? DisplayPipeline.settlingBoost : 1)
        for k in stride(from: 10, to: max(10, perSecond.count - 10), by: 1) {
            let ten = perSecond[k..<(k + 10)].reduce(0, +)
            #expect(Double(ten) <= rate * 10 + 2 * Double(Register.DETECTOR_CALL_CAP) / 10, "\(ten) judgements in ten seconds from \(k) s")
        }
    }

    /// A cover that can never finish a round (an entry dearer than any call may be given) does not keep the faster budget
    /// for ever: with no clean count rising for `settleWithoutProgress`, the budget comes in at its own pace again.
    @Test func theFasterBudgetEndsWithoutProgress() {
        let dear = PixelRect(x: 200, y: 150, w: 120, h: 120)
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 180, h: 370)) + [.init(rect: dear, cost: Register.DETECTOR_CALL_CAP + 100)],
                              wholeCost: { _ in 2 })
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        p.clock = { [unowned judge] in judge.clockNs }
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var t = 0.0, lastBoosted = -1.0
        while t < 90 {
            t += Register.TICK
            _ = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
            if p.bucket.rate > Register.JUDGEMENT_BUDGET + 1e-9 { lastBoosted = t }
        }
        let g = CGRect(x: dear.x, y: dear.y, width: dear.w, height: dear.h)
        #expect(p.lastPlan.covers(g), "the dear picture stays covered, never judged")
        #expect(lastBoosted > 0, "faster at first")
        #expect(lastBoosted < 60, "not after a long stretch without progress: faster until \(lastBoosted) s")
        #expect(p.bucket.rate == Register.JUDGEMENT_BUDGET)
    }

    /// The same dear picture, in a carousel: its pixels change every 7 s, so its cover holds still anew each time, but no
    /// cover's count ever rises. Holding still again does not start the faster budget again without progress in between,
    /// so it ends as above instead of staying on as long as the carousel turns.
    @Test func aCarouselWithNoProgressDoesNotKeepTheFasterBudget() {
        let dear = PixelRect(x: 200, y: 150, w: 120, h: 120)
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 180, h: 370)) + [.init(rect: dear, cost: Register.DETECTOR_CALL_CAP + 100)],
                              wholeCost: { _ in 2 })
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        p.clock = { [unowned judge] in judge.clockNs }
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        var img = Fixtures.blank(600, 400)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var t = 0.0, lastBoosted = -1.0, turns = 0
        while t < 90 {
            t += Register.TICK
            let plan: CoverPlan
            if t >= Double(turns + 1) * 7 {
                turns += 1
                Fixtures.paint(&img, dear, channel: nil, seed: UInt32(40 + turns))
                judge.changed(dear)
                plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [dear], t: t), snapshot: snap, now: t)
            } else {
                plan = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
            }
            #expect(plan.covers(CGRect(x: dear.x, y: dear.y, width: dear.w, height: dear.h)), "the dear picture stays covered at \(t) s")
            if p.bucket.rate > Register.JUDGEMENT_BUDGET + 1e-9 { lastBoosted = t }
        }
        #expect(turns >= 12)
        #expect(lastBoosted > 0, "faster at first")
        #expect(lastBoosted < 60, "not for as long as the carousel turns: faster until \(lastBoosted) s")
    }

    /// A new flag cover is not a cover waiting to lift: before its first re-check, as after, it does not speed the budget up.
    @Test func aNewFlagCoverDoesNotSpeedTheBudgetUp() {
        let bad = StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370))[40].rect
        let judge = CostJudge(entries: [.init(rect: bad, cost: 2)], blindCalls: 0)
        judge.flagged = [bad]
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        p.clock = { [unowned judge] in judge.clockNs }
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        let g = CGRect(x: bad.x, y: bad.y, width: bad.w, height: bad.h)
        var t = 0.0
        while t < 4 {
            t += Register.TICK
            let plan = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t)
            #expect(plan.covers(g, kind: .plain), "covered")
            #expect(p.bucket.rate == Register.JUDGEMENT_BUDGET, "not faster at \(t) s: held \(p.heldLines)")
        }
    }

    /// At a settled screen, frames whose every pixel is the last judged frame's judge nothing, however long it lasts; a frame
    /// that says nothing changed while its pixels did is judged.
    @Test func unchangedFramesAtASettledScreenJudgeNothing() {
        let (run, judge, p) = desktopRun(.full, seconds: 360)
        let at = try! #require(run.settledAt)
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        let img = Fixtures.blank(600, 400)
        let before = judge.serial
        var t = at
        for _ in 0..<(5 * 60 * 4) {
            t += Register.TICK
            let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [], t: t), snapshot: snap, now: t)
            #expect(plan.items.isEmpty && plan.wholeDisplay == nil)
        }
        #expect(judge.serial == before, "no judge call in five minutes of unchanged frames")
        // The capture says nothing changed, but a pixel did: judged.
        var other = img
        Fixtures.paint(&other, PixelRect(x: 200, y: 200, w: 8, h: 8), channel: 1, seed: 5)
        t += Register.TICK
        _ = p.process(Fixtures.frame(other, display: d, scale: 1, dirty: [], t: t), snapshot: snap, now: t)
        #expect(judge.serial > before, "a changed pixel is never taken for an unchanged frame")
    }

    /// With a cover held, unchanged frames are still judged as before (the cover's own checks go on).
    @Test func unchangedFramesStillJudgeWhileACoverIsHeld() {
        let bad = StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370))[40].rect
        let (_, judge, p) = desktopRun(.full, seconds: 120, flagged: [bad])
        #expect(!p.held.isEmpty)
        let before = judge.serial
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        for k in 1...8 {
            let t = 120 + Double(k) * Register.TICK
            _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, dirty: [], t: t), snapshot: snap, now: t)
        }
        #expect(judge.serial > before)
    }

    // MARK: The app's pace of looks (`LookPace`, run by `WatcherController.askForLooks`)

    @Test func noLookIsAskedForWhileAHoldIsOn() {
        let due = LookPace.due(now: 100, mode: .full, wants: [1, 2], leftOver: [1], lastAt: [1: 0, 2: 0], busy: [], waiting: [], holding: true)
        #expect(due.touched.isEmpty && due.offered.isEmpty, "asleep, locked or switched away: the judging queue is not woken")
        let free = LookPace.due(now: 100, mode: .full, wants: [1, 2], leftOver: [1], lastAt: [1: 0, 2: 0], busy: [], waiting: [], holding: false)
        #expect(free.offered == [1, 2])
    }

    @Test func thePaceIsEveryTickForLeftOverWorkAndSlowerOtherwise() {
        func offered(_ mode: EnergyMode, leftOver: Bool, after dt: Double) -> Bool {
            !LookPace.due(now: 10 + dt, mode: mode, wants: [1], leftOver: leftOver ? [1] : [], lastAt: [1: 10], busy: [], waiting: [],
                          holding: false).offered.isEmpty
        }
        for m in EnergyMode.allCases {
            #expect(offered(m, leftOver: true, after: Register.TICK), "left-over work: every tick in \(m)")
            #expect(!offered(m, leftOver: false, after: Register.TICK), "only covers waiting: not every tick in \(m)")
            #expect(offered(m, leftOver: false, after: m.lookEvery))
        }
        // Busy or waiting: the interval counts (touched), but no frame is sent on top of the one already there.
        let due = LookPace.due(now: 20, mode: .full, wants: [1, 2], leftOver: [], lastAt: [1: 10, 2: 10], busy: [1], waiting: [2], holding: false)
        #expect(due.touched == [1, 2] && due.offered.isEmpty)
        // No frame yet from a display: no look.
        #expect(LookPace.due(now: 20, mode: .full, wants: [3], leftOver: [], lastAt: [:], busy: [], waiting: [], holding: false).touched.isEmpty)
    }

    /// Background clean checks of pictures shown clear keep the quick pace: one that flags covers as soon as on main.
    @Test func backgroundCleanChecksAreLookedAtEveryTick() {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 30, w: 600, h: 370)), wholeCost: StillScreenSettlesTests.wholeCost)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: WindowSnapshot(windows: [desktop], time: 0), now: 0)
        p.pending = []; p.dueAgain = []
        #expect(!p.hasLeftOverWork)
        var v = FrameVerdict(regions: [], coverWindow: false, strike: false, hot: false, judgements: 0, overloaded: 0)
        v.secondChecksLeft = 3
        p.noteSecondChecks(v, now: 1)
        #expect(p.hasLeftOverWork, "pictures waiting for a background clean check: every tick")
        p.backgroundSecondChecks = false
        #expect(!p.hasLeftOverWork)
    }

    /// After a hold (sleep, lock, another session) the display needs a frame of a new stream, and that first frame is
    /// judged whole: the frame from before the hold says nothing about what the screen shows now.
    @Test func theFirstFrameAfterAResumeIsJudgedWhole() {
        let judge = CostJudge(entries: [], blindCalls: 0)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        p.clock = { [unowned judge] in judge.clockNs }
        let snap = Fixtures.oneWindow(d.bounds)
        let img = Fixtures.blank(600, 400)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, t: 0, generation: 1), snapshot: snap, now: 0)
        p.cover(because: .displayChanging, until: 2)
        judge.log = []
        let small = PixelRect(x: 10, y: 10, w: 8, h: 8)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [small], t: 5, generation: 2), snapshot: snap, now: 5)
        #expect(judge.log.contains { $0.area.w >= 600 && $0.area.h >= 400 }, "judged whole, not only the reported change: \(judge.log.map(\.area))")
    }
}

