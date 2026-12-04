// SPDX-License-Identifier: Apache-2.0
// A still, harmless screen on a slow Mac must settle: every cover lifts and the looks stop. In the off-screen run of the
// virtual Mac's desktop (`safesightmac-harness static`) eight covers stayed for good on main: the menu bar's whole-window
// cover, and the desktop's covers. Each was waiting for one entry dearer than any call was ever given (the menu bar's
// whole pass, about 42 judgements; a long, thin line of text on the desktop, about 48), because the judgements saved up
// for it were spent by the calls that came before it. These tests drive the real cover layer with a fake judge that
// keeps the detector's order of work and its costs. Synthetic rectangles only; time is simulated.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

/// A fake judge with the detector's order of work and costs: in a call, entries never judged come first (the whole pass
/// right after the first picture), then the ones judged longest ago; an entry is judged only when its whole cost fits
/// what is left of the call's budget, and the cost of the first one that did not fit is reported (`nextCost`). An entry
/// judged before and not reached is shown as judged earlier; one never judged is left unjudged (`overload`). Region
/// entries are the screen's pictures inside the call's area; the whole pass is the call's area.
final class CostJudge: Judging {
    struct Entry { var rect: PixelRect; var cost: Int }
    struct Key: Hashable { var pass: JudgePass; var rect: PixelRect }
    var entries: [Entry]
    /// What a call's whole pass costs, by its area.
    var wholeCost: (PixelRect) -> Int
    /// Pictures that flag whenever judged.
    var flagged: Set<PixelRect> = []
    /// Pictures whose next judgement fails (a model fault): left unjudged, and what was seen of them is forgotten.
    var failNext: Set<PixelRect> = []
    /// The first calls judge nothing (the models still loading): every entry is left unjudged, as on a slow first look.
    var blindCalls: Int
    var lastJudged: [Key: Int] = [:]
    var serial = 0
    /// How often each picture has been judged (freshly), and model faults so far.
    var judgedCount: [PixelRect: Int] = [:]
    var faults = 0
    /// The time each judgement takes (a slow Mac), so a call's time limit caps what it can judge, as it does there; and the
    /// time each call takes whatever it judges (finding pictures, hashing). It is counted on `clockNs`, a clock only this
    /// judge moves, never slept: `still` gives it to the pipeline, so a look's time limit depends on these costs alone,
    /// never on how busy the machine running the tests is.
    var msPerJudgement = 0.0
    var msPerCall = 0.0
    var clockNs: UInt64 = 1_000_000_000
    func spend(ms: Double) { clockNs += UInt64(max(0, ms) * 1_000_000) }
    /// Every call: its area, the budget it was given, and the look it was made in (`look`, set by the test).
    var log: [(area: PixelRect, budget: Int, look: Int)] = []
    var look = 0

    init(entries: [Entry], blindCalls: Int = 2, wholeCost: @escaping (PixelRect) -> Int = { _ in 2 }) {
        self.entries = entries; self.blindCalls = blindCalls; self.wholeCost = wholeCost
    }

    func judgeArea(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int,
                   progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
        serial += 1
        log.append((area, budget, look))
        spend(ms: msPerCall)
        let inside = entries.filter { $0.rect.intersection(area) == $0.rect }
        var tasks: [(Key, Int)] = [(Key(pass: .whole, rect: area), wholeCost(area))] + inside.map { (Key(pass: .region, rect: $0.rect), $0.cost) }
        if blindCalls > 0 {
            blindCalls -= 1
            let out = tasks.map { RegionVerdict(rect: $0.0.rect, display: $0.0.pass == .region ? .contain : .cover, reason: .overload, pass: $0.0.pass) }
            return FrameVerdict(regions: out, coverWindow: false, strike: false, hot: false, judgements: 0, overloaded: out.count)
        }
        // Never judged first (the whole pass right after the first picture), then the longest ago first.
        var fresh = tasks.filter { lastJudged[$0.0] == nil }
        if let w = fresh.firstIndex(where: { $0.0.pass == .whole }), w > 1 { let t = fresh.remove(at: w); fresh.insert(t, at: 1) }
        let again = tasks.filter { lastJudged[$0.0] != nil }.sorted { lastJudged[$0.0]! < lastJudged[$1.0]! }
        tasks = fresh + again
        var left = budget, judgements = 0, nextCost = 0
        var chosen: Set<Key> = []
        for (k, c) in tasks {
            if c > left { if nextCost == 0 { nextCost = c }; continue }
            left -= c; judgements += c; chosen.insert(k)
        }
        var out: [RegionVerdict] = [], overloaded = 0, faultsHere = 0
        for (k, _) in tasks {
            if chosen.contains(k) {
                if k.pass == .region, failNext.contains(k.rect) {
                    failNext.remove(k.rect); faults += 1; faultsHere += 1; lastJudged[k] = nil
                    out.append(RegionVerdict(rect: k.rect, display: .contain, reason: .overload, pass: k.pass)); overloaded += 1
                    continue
                }
                lastJudged[k] = serial
                if k.pass == .region { judgedCount[k.rect, default: 0] += 1 }
                let flag = k.pass == .region && flagged.contains(k.rect)
                out.append(RegionVerdict(rect: k.rect, display: flag ? .cover : .clear, reason: flag ? .bothFamilies : .judgedClean, pass: k.pass))
            } else if lastJudged[k] != nil {
                out.append(RegionVerdict(rect: k.rect, display: .clear, reason: .judgedEarlier, pass: k.pass))
            } else {
                out.append(RegionVerdict(rect: k.rect, display: k.pass == .region ? .contain : .cover, reason: .overload, pass: k.pass))
                overloaded += 1
            }
        }
        // The whole pass first, so a cover for it is made before the pictures' covers that it holds.
        out.sort { ($0.pass == .whole ? 0 : 1) < ($1.pass == .whole ? 0 : 1) }
        spend(ms: Double(judgements) * msPerJudgement)
        return FrameVerdict(regions: out, coverWindow: false, strike: false, hot: false, judgements: judgements, overloaded: overloaded,
                            modelFaults: faultsHere, nextCost: nextCost)
    }
    func setRule(_ rule: DetectorRule) {}

    /// The pixels in `r` changed: every entry over them is new to the judge (the detector's keys are the pixels), never
    /// "judged earlier".
    func changed(_ r: PixelRect) {
        for k in lastJudged.keys where k.rect.intersects(r) { lastJudged[k] = nil }
    }
}

@Suite struct StillScreenSettlesTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))

    /// Small pictures on a grid inside `r`, each costing `cost`.
    static func grid(_ r: PixelRect, side: Int = 16, step: Int = 22, cost: Int = 2) -> [CostJudge.Entry] {
        var out: [CostJudge.Entry] = []
        var y = r.y + 3
        while y + side <= r.maxY - 3 {
            var x = r.x + 3
            while x + side <= r.maxX - 3 { out.append(.init(rect: PixelRect(x: x, y: y, w: side, h: side), cost: cost)); x += step }
            y += step
        }
        return out
    }

    /// A thin strip (short side under 64, more than 2:1) costs what the detector's grown whole pass costs over the
    /// virtual Mac's menu bar; anything else is cheap.
    static func wholeCost(_ a: PixelRect) -> Int { a.shortSide < 64 && max(a.w, a.h) > 2 * a.shortSide ? 42 : 2 }

    struct Run { var frames: [CoverPlan]; var p: DisplayPipeline }

    /// One complete frame at t = 0, then a look at the last frame every quarter second (what the watcher asks for while
    /// `needsAnotherLook`), for `seconds`. `each` runs before every look (to change the screen or the judge).
    func still(_ p: DisplayPipeline, _ img: RGBAImage, _ snap: WindowSnapshot, seconds: Double,
               each: ((Int, inout RGBAImage) -> [PixelRect]?)? = nil) -> [CoverPlan] {
        var img = img
        // A fake judge's clock times the looks, so what a look has time for is the same on any machine.
        if let judge = p.judger as? CostJudge { p.clock = { [unowned judge] in judge.clockNs } }
        var plans = [p.process(Fixtures.frame(img, display: d, scale: 1, t: 0), snapshot: snap, now: 0)]
        for k in 1...Int(seconds * 4) {
            let t = Double(k) * 0.25
            (p.judger as? CostJudge)?.look = k
            if let changed = each?(k, &img) {
                plans.append(p.process(Fixtures.frame(img, display: d, scale: 1, dirty: changed, t: t), snapshot: snap, now: t))
            } else {
                plans.append(p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t), snapshot: snap, now: t))
            }
        }
        return plans
    }

    /// The frame from which nothing was drawn to the end, in seconds, if any.
    static func settledAt(_ plans: [CoverPlan]) -> Double? {
        guard let last = plans.lastIndex(where: { $0.wholeDisplay != nil || !$0.items.isEmpty }) else { return 0 }
        return last + 1 < plans.count ? Double(last + 1) / 4 : nil
    }

    var menuBar: WindowInfo { WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 600, height: 30)) }
    var desktop: WindowInfo { WindowInfo(number: 1, ownerPID: 500, layer: 0, bounds: CGRect(x: 0, y: 30, width: 600, height: 370)) }

    /// The menu bar's whole-window cover. Its window's call holds one entry, the whole pass over the thin strip, that costs
    /// 42 judgements, more than any call is given while the desktop's covers take the budget as it comes (40 a second).
    /// On main the judgements saved up for it were spent first by the calls before it in every look, so that pass was
    /// never judged and the cover never had a clean round while the desktop had anything left to judge. Now a share of what
    /// comes in is set aside for the first call in line, and it is served once that reaches its cost.
    @Test func theMenuBarsDearWholePassIsJudgedWhileTheDesktopStillHasWork() {
        let deskArea = PixelRect(x: 0, y: 30, w: 600, h: 370)
        let judge = CostJudge(entries: Self.grid(deskArea), wholeCost: Self.wholeCost)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 40)
        let menu = CGRect(x: 0, y: 0, width: 600, height: 30)
        let menuGoneAt = plans.lastIndex { $0.items.contains { $0.rect.intersects(menu.insetBy(dx: 1, dy: 1)) } }.map { Double($0 + 1) / 4 }
        #expect(judge.lastJudged[CostJudge.Key(pass: .whole, rect: PixelRect(x: 0, y: 0, w: 600, h: 30))] != nil, "the menu bar's whole pass was judged")
        #expect((menuGoneAt ?? 0) <= 30, "the menu bar's covers lift while the desktop is still being judged: gone at \(menuGoneAt.map { "\($0) s" } ?? "never"); held \(p.heldLines)")
    }

    /// Desktop covers held for one dear entry: a long, thin line of text costs 48 judgements (16 pieces, three models). As
    /// on the virtual Mac, each call is held to the time a look may take (here 12 judgements), the first look has spent
    /// the bucket, and the desktop holds covers of several sizes over the same pictures (what merges and the first slow
    /// looks leave), which take turns. On main the line's call saved up only while it was reached in the same look, and the
    /// calls before it spent what came in, so it was judged only when the bucket happened to fill: the covers kept their
    /// count for minutes at a time, and the screen did not settle within five minutes. Now it settles, and the looks stop.
    @Test func desktopCoversHeldForOneDearPictureLift() {
        let line = PixelRect(x: 320, y: 380, w: 260, h: 12)
        let judge = CostJudge(entries: Self.grid(PixelRect(x: 0, y: 30, w: 300, h: 370)) + Self.grid(PixelRect(x: 300, y: 30, w: 300, h: 340))
                                  + [.init(rect: line, cost: 48)], blindCalls: 2, wholeCost: Self.wholeCost)
        judge.msPerJudgement = 0.5
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: 6)
        let snap = WindowSnapshot(windows: [desktop, menuBar], time: 0)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 300) { k, _ in
            guard k == 1 else { return nil }
            p.bucket.spend(Int(Register.JUDGEMENT_BURST))
            let t = JudgeTarget.window(number: desktop.number, ownerPID: desktop.ownerPID)
            p.held += [CGRect(x: 0, y: 0, width: 600, height: 370), CGRect(x: 0, y: 100, width: 600, height: 270),
                       CGRect(x: 200, y: 200, width: 400, height: 170), CGRect(x: 310, y: 340, width: 280, height: 30)].map {
                DisplayPipeline.Held(target: t, rel: $0, whole: false, kind: .plain, clean: 0)
            }
            return nil
        }
        #expect((judge.judgedCount[line] ?? 0) >= Register.VIDEO_VOTE, "the dear line was judged \(judge.judgedCount[line] ?? 0) times")
        let at = Self.settledAt(plans)
        #expect(at != nil, "settled; held \(p.heldLines)")
        #expect(!p.needsAnotherLook, "nothing left to judge: the looks stop")
    }

    /// Many entries per round: a cover over most of the desktop that needs about 1,000 entries judged for each clean
    /// round, far more than one call or one second's budget. Its rounds gather over many looks while the pixels under it
    /// stay the same, so it still lifts after four of them, and no sooner.
    @Test func aCoverNeedingMoreEntriesThanAnyLookCanJudgeStillLifts() {
        let judge = CostJudge(entries: Self.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), side: 8, step: 15), blindCalls: 1)
        #expect(judge.entries.count >= 1000)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let plans = still(p, Fixtures.blank(600, 400), Fixtures.oneWindow(d.bounds), seconds: 300)
        let at = Self.settledAt(plans)
        #expect(at != nil, "settled; held \(p.heldLines)")
        // Four rounds of every picture (two judgements each) at the rate the budget comes in while covers wait to lift
        // (`settlingBoost` times 40 a second since the sixth live run), after the bucket's first 400. The evidence asked
        // for is the same: every picture judged clean four times, below.
        let least = (Double(4 * 2 * judge.entries.count) - Register.JUDGEMENT_BURST) / (Register.JUDGEMENT_BUDGET * DisplayPipeline.settlingBoost)
        if let at { #expect(at >= least * 0.9, "not before four whole rounds: settled at \(at) s, four rounds need about \(least) s") }
        #expect(judge.judgedCount.values.allSatisfy { $0 >= Register.VIDEO_VOTE }, "every picture judged clean four times before the lift")
        #expect(!p.needsAnotherLook)
    }

    // MARK: Fail closed, with the dear entries served in turn

    /// A flagged picture on the same busy, still screen stays covered for good, with a dear entry saved up for next to it;
    /// the menu bar, with nothing flagged in it, still settles.
    @Test func aFlaggedPictureStaysCovered() {
        let deskArea = PixelRect(x: 0, y: 30, w: 600, h: 370)
        var entries = Self.grid(deskArea)
        let bad = entries[40].rect
        entries.append(.init(rect: PixelRect(x: 400, y: 386, w: 190, h: 10), cost: 48))
        let judge = CostJudge(entries: entries, wholeCost: Self.wholeCost)
        judge.flagged = [bad]
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let plans = still(p, Fixtures.blank(600, 400), WindowSnapshot(windows: [desktop, menuBar], time: 0), seconds: 200)
        let g = CGRect(x: bad.x, y: bad.y, width: bad.w, height: bad.h)
        let firstCovered = plans.firstIndex { $0.covers(g, kind: .plain) }
        #expect(firstCovered != nil)
        if let firstCovered { #expect(plans[firstCovered...].allSatisfy { $0.covers(g, kind: .plain) }, "never lifted once flagged") }
        #expect(p.needsAnotherLook, "a flagged cover is still held")
        let menu = CGRect(x: 0, y: 0, width: 600, height: 30).insetBy(dx: 1, dy: 1)
        #expect(!plans.last!.items.contains { $0.rect.intersects(menu) }, "the menu bar settled: \(p.heldLines)")
    }

    /// A model failure in the middle of a round blocks that round: the cover does not lift on it, and lifts only after
    /// four clean rounds in which every entry was really judged.
    @Test func aModelFailureMidRoundBlocksTheLift() {
        let line = PixelRect(x: 320, y: 380, w: 260, h: 12)
        let entries = Self.grid(PixelRect(x: 0, y: 0, w: 600, h: 370)) + [.init(rect: line, cost: 48)]
        let judge = CostJudge(entries: entries, blindCalls: 1)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        // The dear line fails every time it is judged for the first minute: no round can complete while it does.
        var plans: [CoverPlan] = []
        plans = still(p, Fixtures.blank(600, 400), Fixtures.oneWindow(d.bounds), seconds: 200) { k, _ in
            if k <= 240 { judge.failNext.insert(line) } else { judge.failNext.remove(line) }
            return nil
        }
        let g = CGRect(x: line.x, y: line.y, width: line.w, height: line.h)
        #expect(judge.faults > 0, "the failure was met")
        #expect(plans[1...240].allSatisfy { $0.covers(g) }, "covered while every judgement of it failed")
        #expect(judge.judgedCount[line, default: 0] >= Register.VIDEO_VOTE, "four real judgements before the lift")
        #expect(Self.settledAt(plans) != nil, "then it settles; held \(p.heldLines)")
    }

    /// A change under a cover starts its count again, even while dear entries are being saved up for: the clean judgements
    /// it had gathered no longer count, and it stays until four more clean rounds of what it hides now.
    @Test func aChangeUnderACoverStartsItsCountAgain() {
        let line = PixelRect(x: 320, y: 380, w: 260, h: 12)
        let judge = CostJudge(entries: Self.grid(PixelRect(x: 0, y: 0, w: 600, h: 370)) + [.init(rect: line, cost: 48)], blindCalls: 1)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let spot = PixelRect(x: 330, y: 382, w: 4, h: 4)
        let g = CGRect(x: spot.x, y: spot.y, width: spot.w, height: spot.h)
        func countOverSpot() -> Int {
            p.held.filter { p.fullRect($0, snap, p.visibleByTarget(snap))?.intersects(g) ?? false }.map(\.clean).max() ?? -1
        }
        var before = -1, after = -1
        // The change comes at the first look at which the cover over the spot has gathered a clean judgement (at a fixed 40 s
        // before the sixth live run's fixes; the covers now lift sooner than that).
        var changeAt = Int.max
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 120) { k, img in
            if changeAt != .max, k == changeAt + 1 { after = countOverSpot() }
            guard changeAt == .max, countOverSpot() >= 1 else { return nil }
            changeAt = k
            before = countOverSpot()
            img.pixels[(spot.y * 600 + spot.x) * 4] = 7
            return [spot]
        }
        guard changeAt < plans.count - 8 else { Issue.record("no cover over the spot gathered a clean judgement"); return }
        #expect(before > 0, "clean judgements were gathered over the spot before the change: \(before)")
        #expect(after >= 0 && after < before && after <= 1, "the change started the count again: \(before) before, \(after) after")
        // Four new rounds take far longer than the next few looks: still covered just after.
        #expect(plans[changeAt...(changeAt + 8)].allSatisfy { $0.covers(g) }, "still covered right after the change")
    }

    // MARK: The line for saved-up judgements never holds other work back

    /// A window whose content keeps changing (a video, typing) spends more than comes in at every look, while a cover
    /// elsewhere saves up for a dear line of text. The busy window's new changes are never held back for the cover saving
    /// up: they are judged with budget at most looks, and never wait more than two seconds (eight looks) in a row (work left over from
    /// earlier looks takes a turn before them every few looks). Nothing else is starved either: pictures left unjudged by a model failure (first judgements, judged
    /// again over the same area) are judged, a flagged picture is judged again with budget, and the cover saving up is
    /// served, from the share set aside for it. `callWallMs`/`msPerCall` > 0 make looks run out of time as well.
    func busyElsewhere(callWallMs: Double, msPerCall: Double, seconds: Double) {
        // The busy window, and two quiet ones well clear of it (so its changes never reach them).
        let busy = PixelRect(x: 0, y: 0, w: 240, h: 400)
        let changed = PixelRect(x: 0, y: 0, w: 200, h: 400)
        let busyEntries = Self.grid(busy, side: 14, step: 18)
        let line = PixelRect(x: 370, y: 180, w: 220, h: 12)
        let failing = Self.grid(PixelRect(x: 360, y: 210, w: 120, h: 190))
        let bad = PixelRect(x: 520, y: 300, w: 40, h: 40)
        let judge = CostJudge(entries: busyEntries + Self.grid(PixelRect(x: 360, y: 0, w: 240, h: 170)) + [.init(rect: line, cost: 48)]
                                  + failing + [.init(rect: bad, cost: 2)], blindCalls: 0)
        judge.flagged = [bad]
        judge.failNext = Set(failing.map(\.rect))
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: [WindowInfo(number: 1, ownerPID: 501, layer: 0, bounds: CGRect(x: 0, y: 0, width: 240, height: 400)),
                                            WindowInfo(number: 2, ownerPID: 502, layer: 0, bounds: CGRect(x: 360, y: 0, width: 240, height: 200)),
                                            WindowInfo(number: 3, ownerPID: 503, layer: 0, bounds: CGRect(x: 360, y: 200, width: 240, height: 200))], time: 0)
        let t2 = JudgeTarget.window(number: 2, ownerPID: 502)
        var outOfTime = 0
        _ = still(p, Fixtures.blank(600, 400), snap, seconds: seconds) { k, img in
            if k == 1 {
                p.held.append(DisplayPipeline.Held(target: t2, rel: CGRect(x: 0, y: 0, width: 240, height: 200), whole: false, kind: .plain, clean: 0))
                p.callWallMs = callWallMs
                judge.msPerCall = msPerCall
            }
            outOfTime += p.lastTimings.leftForLater
            // The busy window's content changes at every look: all of it is new, and wants more than comes in.
            for e in busyEntries { judge.lastJudged[CostJudge.Key(pass: .region, rect: e.rect)] = nil }
            judge.lastJudged[CostJudge.Key(pass: .whole, rect: busy)] = nil
            img.pixels[(5 * 600 + 5) * 4] = UInt8(k % 200)
            return [changed]
        }
        let looks = Int(seconds * 4)
        let busyLooks = Set(judge.log.filter { $0.area.intersects(changed) && $0.area.maxX <= busy.maxX && $0.budget > 0 }.map(\.look)).sorted()
        #expect(Double(busyLooks.count) >= 0.5 * Double(looks), "the busy window's new changes were judged with budget at \(busyLooks.count) of \(looks) looks")
        let longestWait = zip(busyLooks, busyLooks.dropFirst()).map { $1 - $0 - 1 }.max() ?? looks
        #expect(longestWait <= 8, "the busy window's new changes waited at most \(longestWait) looks in a row")
        if callWallMs.isFinite { #expect(outOfTime > 0, "looks ran out of time") }
        #expect(judge.faults > 0, "the first judgements in the third window failed")
        #expect(failing.allSatisfy { (judge.judgedCount[$0.rect] ?? 0) >= 1 }, "pictures left unjudged by a failure were judged again: \(failing.filter { judge.judgedCount[$0.rect] == nil }.count) never")
        let badChecks = judge.log.filter { $0.area.intersection(bad) != nil && $0.budget > 0 }.count
        #expect(badChecks >= 10, "the flagged picture was judged again with budget: \(badChecks) times")
        #expect((judge.judgedCount[line] ?? 0) >= 1, "the cover saving up was served")
        let g = CGRect(x: bad.x, y: bad.y, width: bad.w, height: bad.h)
        #expect(p.lastPlan.covers(g, kind: .plain), "the flagged picture is still covered")
    }

    @Test func busyWindowElsewhereNeverStarvesPendingWorkFlaggedRechecksOrTheSaver() {
        busyElsewhere(callWallMs: .infinity, msPerCall: 0, seconds: 90)
    }

    /// The same with looks that run out of time: each call takes 4 ms against a 10 ms limit, so the third window is often
    /// left for a later look.
    @Test func busyWindowElsewhereNeverStarvesAnythingWhenLooksRunOutOfTime() {
        busyElsewhere(callWallMs: 10, msPerCall: 4, seconds: 120)
    }

    /// A flagged picture's cover due to be judged again (`RECHECK_FLAGGED_EVERY`) is judged with budget while another cover
    /// saves up for a dear entry: on main every call but the first in line was given nothing until it had been served.
    @Test func aDueFlaggedRecheckIsNeverHeldBackForASaver() {
        let line = PixelRect(x: 320, y: 380, w: 260, h: 12)
        let bad = PixelRect(x: 40, y: 40, w: 40, h: 40)
        let judge = CostJudge(entries: [.init(rect: line, cost: 400), .init(rect: bad, cost: 2)], blindCalls: 0)
        judge.flagged = [bad]
        // The dear line was judged clean before (shown as judged earlier meanwhile): its cover saves up to judge it again.
        judge.lastJudged[CostJudge.Key(pass: .region, rect: line)] = 0
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let t = JudgeTarget.window(number: 10, ownerPID: 500)
        _ = still(p, Fixtures.blank(600, 400), Fixtures.oneWindow(d.bounds), seconds: 30) { k, _ in
            if k == 1 {
                p.bucket.spend(Int(Register.JUDGEMENT_BURST))
                p.held.append(DisplayPipeline.Held(target: t, rel: CGRect(x: 300, y: 200, width: 300, height: 200), whole: false, kind: .plain, clean: 0))
                judge.log = []
            }
            return nil
        }
        let rechecks = judge.log.dropFirst(8).filter { $0.area == bad }
        #expect(rechecks.count >= 5, "the flagged cover was judged again on its rhythm: \(rechecks.count) times")
        #expect(rechecks.filter { $0.budget > 0 }.count >= rechecks.count - 1, "with budget, not held back for the cover saving up: \(rechecks.map(\.budget))")
    }

    /// Covers take turns when a look has time for only two (or one): the cover first in line goes first only once there is
    /// enough for it, and is not counted in the turns, so every other cover still gets its turn. Before, it went first at
    /// every look and the turns moved on by two: with covers A, B, C, D and C first in line, B never had a turn.
    @Test func theFirstInLineNeverTakesAnotherCoversTurn() {
        let areas = [PixelRect(x: 0, y: 0, w: 290, h: 190), PixelRect(x: 310, y: 0, w: 290, h: 190),
                     PixelRect(x: 0, y: 210, w: 290, h: 190), PixelRect(x: 310, y: 210, w: 290, h: 190)]
        let line = PixelRect(x: 10, y: 380, w: 270, h: 12)
        let judge = CostJudge(entries: areas.flatMap { Self.grid($0, step: 40) } + [.init(rect: line, cost: 100)], blindCalls: 0)
        // The line was judged clean before; the first look judges the rest in full, and leaves nothing over.
        judge.lastJudged[CostJudge.Key(pass: .region, rect: line)] = 0
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let t = JudgeTarget.window(number: 10, ownerPID: 500)
        let snap = Fixtures.oneWindow(d.bounds)
        _ = still(p, Fixtures.blank(600, 400), snap, seconds: 30) { k, _ in
            if k == 1 {
                // From now on each call takes 3 ms against a 4 ms limit: two covers are judged a look (one, when slower).
                judge.msPerCall = 3
                p.callWallMs = 4
                p.bucket.spend(Int(Register.JUDGEMENT_BURST))
                judge.log = []
                p.held = areas.map { DisplayPipeline.Held(target: t, rel: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h), whole: false, kind: .plain, clean: 0) }
            }
            // One picture under each cover fails every time it is judged: no cover lifts, so they keep taking turns.
            for a in areas { judge.failNext.insert(Self.grid(a, step: 40)[0].rect) }
            return nil
        }
        let perCover = areas.map { a in judge.log.filter { $0.area == a }.count }
        #expect(perCover.allSatisfy { $0 >= 15 }, "every cover had its turns: \(perCover)")
        #expect((judge.judgedCount[line] ?? 0) >= 1, "the cover first in line was served too")
    }

    /// The `FULL_REJUDGE` pass at a still screen judges every window again. When a look has no time for some of them, they
    /// show what was judged before, unchanged, until their turn, and are then judged again with budget: nothing is blurred
    /// or covered for want of time, so a still screen cannot flicker at every pass. The looks go on here (a flagged picture
    /// stays covered), so the passes do.
    @Test func fullPassesAtAStillScreenDoNotFlickerAndEveryWindowIsJudgedAgain() {
        var windows: [WindowInfo] = [], entries: [CostJudge.Entry] = [], areas: [PixelRect] = []
        for k in 0..<6 {
            let r = PixelRect(x: k * 100, y: 0, w: 100, h: 400)
            areas.append(r)
            windows.append(WindowInfo(number: UInt32(1 + k), ownerPID: Int32(600 + k), layer: 0, bounds: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)))
            entries += Self.grid(r, step: 30)
        }
        let bad = entries[3].rect
        let judge = CostJudge(entries: entries, blindCalls: 0)
        judge.flagged = [bad]
        judge.msPerCall = 2
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: 5)
        var passes: [Int] = [], lastPass = p.lastFullPass
        let plans = still(p, Fixtures.blank(600, 400), WindowSnapshot(windows: windows, time: 0), seconds: 300) { k, _ in
            if p.lastFullPass != lastPass { passes.append(k - 1); lastPass = p.lastFullPass }
            return nil
        }
        let g = CGRect(x: bad.x, y: bad.y, width: bad.w, height: bad.h)
        #expect(plans.last!.covers(g, kind: .plain), "the flagged picture stays covered")
        // The flagged picture's window stays covered (its first looks left it unjudged too long, and the flag keeps every
        // cover over it). From 100 s on, nothing else is drawn, through every full pass after it (one every 30 s).
        let flaggedWindow = CGRect(x: 0, y: 0, width: 100, height: 400).insetBy(dx: 1, dy: 1)
        func calm(_ plan: CoverPlan) -> Bool { plan.wholeDisplay == nil && plan.items.allSatisfy { flaggedWindow.contains($0.rect.insetBy(dx: 1, dy: 1)) } }
        let strays = plans.indices.filter { $0 >= 400 && !calm(plans[$0]) }.map { Double($0) / 4 }
        #expect(strays.isEmpty, "something else was drawn at \(strays.prefix(8)) s")
        // Each full pass from 100 s on judges every window again, with budget, within 5 s (some at later looks).
        let late = passes.filter { $0 >= 400 }
        #expect(late.count >= 5, "full passes from 100 s: \(late)")
        for pass in late {
            let missed = areas.filter { a in !judge.log.contains { $0.area == a && $0.budget > 0 && $0.look >= pass && $0.look <= pass + 20 } }
            #expect(missed.isEmpty, "the pass at look \(pass) left \(missed.count) windows unjudged for 5 s")
        }
        #expect(judge.log.contains { $0.look > 400 && passes.contains($0.look - 1) && $0.budget > 0 }, "some window waited for a later look")
        #expect(p.needsAnotherLook, "the looks go on, so the full passes do")
    }

    // MARK: What a still look never shows as judged before

    /// A screen of four windows (the first holding a flagged picture, so the looks go on) settled; then a look at the last
    /// frame with no time for any window, on the `FULL_REJUDGE` rhythm, after `change` (a window moved, opened or turned
    /// hot, or work left over). Returns that look's plan.
    func outOfTimeFullPass(_ change: (DisplayPipeline, inout [WindowInfo]) -> Void) -> CoverPlan {
        var windows: [WindowInfo] = [], entries: [CostJudge.Entry] = []
        for k in 0..<4 {
            let r = PixelRect(x: k * 150, y: 0, w: 150, h: 400)
            windows.append(WindowInfo(number: UInt32(1 + k), ownerPID: Int32(700 + k), layer: 0, bounds: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)))
            entries += Self.grid(r, step: 40)
        }
        let judge = CostJudge(entries: entries, blindCalls: 0)
        judge.flagged = [entries[2].rect]
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let plans = still(p, Fixtures.blank(600, 400), WindowSnapshot(windows: windows, time: 0), seconds: 20)
        #expect(!plans.last!.covers(CGRect(x: 160, y: 10, width: 400, height: 380)), "settled before the look (only the flagged window covered)")
        change(p, &windows)
        p.callWallMs = 0
        p.lastFullPass = -1000
        return p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 20.25), snapshot: WindowSnapshot(windows: windows, time: 0), now: 20.25)
    }

    /// Control: with nothing changed, a still look with no time for a full pass shows what was judged before.
    @Test func anOutOfTimeFullPassShowsWhatWasJudgedBefore() {
        let plan = outOfTimeFullPass { _, _ in }
        #expect(!plan.covers(CGRect(x: 160, y: 10, width: 400, height: 380)), "nothing blurred for want of time")
    }

    @Test func anOutOfTimeFullPassBlursAMovedWindow() {
        let plan = outOfTimeFullPass { _, w in
            w[3] = WindowInfo(number: w[3].number, ownerPID: w[3].ownerPID, layer: 0, bounds: CGRect(x: 450, y: 60, width: 150, height: 340))
        }
        #expect(plan.covers(CGRect(x: 450, y: 60, width: 150, height: 340)), "its new place is blurred until judged")
        #expect(plan.covers(CGRect(x: 450, y: 0, width: 150, height: 60)), "and what its old place now shows")
    }

    @Test func anOutOfTimeFullPassBlursANewWindow() {
        let plan = outOfTimeFullPass { _, w in
            w.insert(WindowInfo(number: 99, ownerPID: 799, layer: 0, bounds: CGRect(x: 200, y: 100, width: 200, height: 150)), at: 0)
        }
        #expect(plan.covers(CGRect(x: 200, y: 100, width: 200, height: 150)), "a window seen before its frame is blurred until judged")
    }

    @Test func anOutOfTimeFullPassBlursAHotWindow() {
        let plan = outOfTimeFullPass { p, _ in p.hot.insert(.window(number: 2, ownerPID: 701)) }
        #expect(plan.covers(CGRect(x: 150, y: 0, width: 150, height: 400)), "a hot window is blurred until judged")
    }

    @Test func anOutOfTimeFullPassBlursWorkLeftOver() {
        let plan = outOfTimeFullPass { p, _ in p.pending = [CGRect(x: 300, y: 0, width: 150, height: 400)] }
        #expect(plan.covers(CGRect(x: 300, y: 0, width: 150, height: 400)), "work left unjudged stays blurred")
    }

    /// A window a still look's full pass could not judge with budget waits as judged before, unchanged, while it has no
    /// budget (up to `KEPT_WHILE_JUDGED_AGAIN`, above). (Until the sixth live run it waited `JUDGING_STALL` at most and was then blurred whole: on the virtual
    /// Mac, where one window is the size of the display, that was the whole display for as long as the budget stayed short.
    /// Rewritten for that change, and stricter on what changes: before, a change in the waiting window was looked at only
    /// as the old test's limit allowed; now the first pixel that changes in it is covered in that same look, and stays
    /// covered with no budget to judge it, and its flagged picture stays covered all along.)
    /// ...and for `KEPT_WHILE_JUDGED_AGAIN` at most: with the bucket kept empty, it is then blurred until it is judged.
    /// (`JUDGING_STALL`, 5 s, until the sixth live run.)
    @Test func aWindowLeftWithoutBudgetIsBlurredAfterTheKeepLimit() {
        var windows: [WindowInfo] = [], entries: [CostJudge.Entry] = []
        for k in 0..<4 {
            let r = PixelRect(x: k * 150, y: 0, w: 150, h: 400)
            windows.append(WindowInfo(number: UInt32(1 + k), ownerPID: Int32(700 + k), layer: 0, bounds: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)))
            entries += Self.grid(r, step: 40)
        }
        let judge = CostJudge(entries: entries, blindCalls: 0)
        judge.flagged = [entries[2].rect]
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: windows, time: 0)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 20.25 + Register.KEPT_WHILE_JUDGED_AGAIN + 5) { k, _ in
            if k == 81 { p.lastFullPass = -1000 }          // a full pass at 20.25 s
            if k == 81 { p.bucket.spend(1000); p.setBudgetShare(0) }   // and from then on, no budget at all
            return nil
        }
        let g = CGRect(x: 160, y: 10, width: 130, height: 380)
        let limit = Int(Register.KEPT_WHILE_JUDGED_AGAIN * 4)
        #expect(plans[81...(81 + limit - 4)].allSatisfy { !$0.covers(g) }, "shown as judged before at first")
        let blurredAt = plans.indices.first { $0 > 81 && plans[$0].covers(g) }
        #expect(blurredAt != nil, "blurred once it had waited too long without budget")
        if let b = blurredAt { #expect(Double(b - 81) / 4 <= Register.KEPT_WHILE_JUDGED_AGAIN + 0.5, "blurred after \(Double(b - 81) / 4) s") }
        if let b = blurredAt { #expect(plans[b...].allSatisfy { $0.covers(g) }, "and stays blurred while it has no budget") }
    }

    @Test func aWindowLeftWithoutBudgetStaysAsJudgedUntilItChanges() {
        var windows: [WindowInfo] = [], entries: [CostJudge.Entry] = []
        for k in 0..<4 {
            let r = PixelRect(x: k * 150, y: 0, w: 150, h: 400)
            windows.append(WindowInfo(number: UInt32(1 + k), ownerPID: Int32(700 + k), layer: 0, bounds: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)))
            entries += Self.grid(r, step: 40)
        }
        let judge = CostJudge(entries: entries, blindCalls: 0)
        judge.flagged = [entries[2].rect]
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: windows, time: 0)
        let spot = PixelRect(x: 200, y: 200, w: 8, h: 8)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 40) { k, img in
            if k == 81 { p.lastFullPass = -1000 }          // a full pass at 20.25 s
            if k == 81 { p.bucket.spend(1000); p.setBudgetShare(0) }   // and from then on, no budget at all
            guard k == 141 else { return nil }             // 15 s later, three times the old limit, a change in it
            Fixtures.paint(&img, spot, channel: nil, seed: 31)
            judge.changed(spot)
            return [spot]
        }
        let g = CGRect(x: 160, y: 10, width: 130, height: 380)
        let flagged = CGRect(x: entries[2].rect.x, y: entries[2].rect.y, width: entries[2].rect.w, height: entries[2].rect.h)
        #expect(plans[81...140].allSatisfy { !$0.covers(g) }, "shown as judged before, unchanged, for 15 s without budget")
        #expect(plans[141...].allSatisfy { $0.covers(CGRect(x: spot.x, y: spot.y, width: spot.w, height: spot.h)) }, "the change is covered at once, and stays covered unjudged")
        let firstFlagged = plans.firstIndex { $0.covers(flagged, kind: .plain) }
        #expect(firstFlagged != nil && plans[firstFlagged!...].allSatisfy { $0.covers(flagged, kind: .plain) }, "the flagged picture stays covered")
    }

    /// On a Mac too slow for its dearest entry (about 7 ms a judgement: a whole pass of 400 judgements would take 2.8 s, more
    /// than half of `JUDGING_STALL`), the saving for it is given up (`againBudget`). What waits on it as judged before is
    /// then covered once it has waited `KEPT_WHILE_JUDGED_AGAIN`, and stays covered: it is never left in sight for good.
    @Test func onAMacTooSlowForAnEntryWhatWaitsOnItIsCoveredAtTheKeepLimit() {
        let full = PixelRect(x: 0, y: 0, w: 600, h: 400)
        let judge = CostJudge(entries: Self.grid(full, step: 40), blindCalls: 0, wholeCost: { $0 == full ? Register.DETECTOR_CALL_CAP : 2 })
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let start = 40  // 10 s: settled with all the budget it wants
        let wholeKey = CostJudge.Key(pass: .whole, rect: full)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 10 + Register.KEPT_WHILE_JUDGED_AGAIN + 15) { k, img in
            guard k == start else { return nil }
            #expect(p.held.isEmpty, "settled first")
            p.setBudgetShare(Register.JUDGEMENT_BUDGET)
            judge.msPerJudgement = 7; p.msPerJudgement = 7; p.callWallMs = Register.JUDGE_CALL_WALL * 1000
            judge.lastJudged[wholeKey] = nil      // the whole window's pass is to be judged again, on the same pixels
            p.lastFullPass = -1000                // at a full re-judge, which the next real change (a corner) starts
            img.pixels[(396 * 600 + 596) * 4] = 9
            return [PixelRect(x: 592, y: 392, w: 8, h: 8)]
        }
        let g = CGRect(x: 100, y: 100, width: 400, height: 200)   // well inside the window (clear of its control band)
        let limit = Int(Register.KEPT_WHILE_JUDGED_AGAIN * 4)
        #expect(judge.lastJudged[wholeKey] == nil, "the dear whole pass was never judged on this Mac")
        #expect(plans[(start + 1)...(start + limit - 4)].allSatisfy { !$0.covers(g) }, "shown as judged before while it waits")
        let coveredAt = plans.indices.first { $0 > start && plans[$0].covers(g) }
        #expect(coveredAt != nil, "covered once it had waited too long")
        if let c = coveredAt {
            #expect(Double(c - start) / 4 <= Register.KEPT_WHILE_JUDGED_AGAIN + 1, "covered after \(Double(c - start) / 4) s")
            #expect(plans[c...].allSatisfy { $0.covers(g) }, "and stays covered")
        }
    }

    /// A window waiting past the keep limit without budget is covered. When budget comes back, its pictures are due to be
    /// judged afresh, and a model fails on them in every call: a call in which a model failed does not end the window's
    /// wait (faults cover more), and its pictures stay covered all along (what is covered stays covered until judged).
    @Test func aCallWhereAModelFailedDoesNotEndTheWait() {
        var windows: [WindowInfo] = [], entries: [CostJudge.Entry] = []
        for k in 0..<4 {
            let r = PixelRect(x: k * 150, y: 0, w: 150, h: 400)
            windows.append(WindowInfo(number: UInt32(1 + k), ownerPID: Int32(700 + k), layer: 0, bounds: CGRect(x: r.x, y: r.y, width: r.w, height: r.h)))
            entries += Self.grid(r, step: 40)
        }
        let target = JudgeTarget.window(number: 2, ownerPID: 701)
        let sick = Set(entries.filter { $0.rect.x >= 150 && $0.rect.maxX <= 300 }.map(\.rect))
        let judge = CostJudge(entries: entries, blindCalls: 0)
        judge.flagged = [entries[2].rect]   // in the first window: it is rechecked, so the looks go on (as above)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [], callWallMs: .infinity)
        let snap = WindowSnapshot(windows: windows, time: 0)
        let back = 81 + Int(Register.KEPT_WHILE_JUDGED_AGAIN * 4) + 8
        var faultsBefore = 0, faultLooks = 0, wasWaiting = false
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: Double(back) / 4 + 20) { k, _ in
            if k == 81 { p.lastFullPass = -1000; p.bucket.spend(1000); p.setBudgetShare(0) }
            if k == back {
                #expect(p.dueSince[target] != nil, "waiting, past the limit")
                p.setBudgetShare(Register.JUDGEMENT_BUDGET); p.bucket.give(400)
                // Its pictures are due to be judged afresh (their clean verdicts have lapsed), on the same pixels.
                for r in sick { judge.lastJudged[CostJudge.Key(pass: .region, rect: r)] = nil }
            }
            if k > back, judge.faults > faultsBefore, wasWaiting {
                // The last look's call over the window, waiting, failed on its pictures: it is waiting still.
                faultLooks += 1
                #expect(p.dueSince[target] != nil, "still waiting after a call where a model failed (look \(k - 1))")
            }
            faultsBefore = judge.faults; wasWaiting = p.dueSince[target] != nil
            if k >= back { judge.failNext = sick }
            return nil
        }
        #expect(faultLooks >= 5, "the model failed in \(faultLooks) looks")
        for r in sick {
            let g = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
            #expect(plans[back...].allSatisfy { $0.covers(g) }, "\(r) stays covered while the model fails on it")
        }
    }

    /// A window's dear whole pass saving up (a call the parts make, over the whole window), and covers of the same window
    /// that a smaller call made, judged again by that call (step 3b). The group's call takes a saving over only from a
    /// group call of the last look whose area shrank, never from a call the parts made: otherwise the whole pass lost what
    /// it saved to the group in every look and was never judged.
    @Test func aGroupOfCoversNeverTakesTheSavingOfACallThePartsMake() {
        let judge = CostJudge(entries: Self.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), step: 40), blindCalls: 0)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 1)
        #expect(Self.settledAt(plans) != nil && p.held.isEmpty, "settled first")
        let target = JudgeTarget.window(number: 10, ownerPID: 500)
        let whole = DisplayPipeline.CallKey(target: target, area: PixelRect(x: 0, y: 0, w: 600, h: 400))
        let group = DisplayPipeline.CallKey(target: target, area: PixelRect(x: 0, y: 0, w: 300, h: 200))
        p.saving[whole] = DisplayPipeline.Saving(cost: 300, turn: 0, since: 1)
        var h = DisplayPipeline.Held(target: target, rel: CGRect(x: 40, y: 40, width: 100, height: 80), whole: false, kind: .plain, clean: 0, fromOverload: true)
        h.call = CGRect(x: 0, y: 0, width: 300, height: 200)
        p.held = [h]
        judge.log = []
        _ = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 2), snapshot: snap, now: 2)
        let groupCalls = judge.log.filter { $0.area == group.area }
        #expect(!groupCalls.isEmpty, "the group's call is made")
        #expect(groupCalls.allSatisfy { $0.budget < 300 }, "and is not given what the whole pass saved: \(groupCalls.map(\.budget))")
        #expect(p.saving[group] == nil, "nor keeps it: \(p.saving)")
        #expect(p.prevOrigins == [group], "the group's call is remembered for the next look")
    }

    // MARK: Covers judged again by the call that made them (step 3b)

    /// A settled window, then covers put by hand: the calls the next look makes, by area.
    func callsFor(_ covers: [DisplayPipeline.Held]) -> [PixelRect] {
        let judge = CostJudge(entries: Self.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), step: 40), blindCalls: 0)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let plans = still(p, Fixtures.blank(600, 400), snap, seconds: 1)
        #expect(Self.settledAt(plans) != nil && p.held.isEmpty, "settled first")
        p.held = covers
        judge.log = []
        _ = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 2), snapshot: snap, now: 2)
        return judge.log.map(\.area)
    }
    func near(_ a: PixelRect, _ b: CGRect) -> Bool {
        abs(CGFloat(a.x) - b.minX) <= 1 && abs(CGFloat(a.y) - b.minY) <= 1 && abs(CGFloat(a.maxX) - b.maxX) <= 1 && abs(CGFloat(a.maxY) - b.maxY) <= 1
    }

    /// A cover ever found flagged needs its own call, at its own size, every round: never only the call that made it
    /// (a picture can flag only when looked at closely). A cover never flagged beside it is judged by that call, over the
    /// call's area (here, 200x150 points of a 600x400 call), or over its own box when it stands in a small corner of that
    /// area (100x80: a thirtieth of it, `groupShrinksBelow`). Rewritten for the seventh live run, when the second case
    /// was added: the flagged cover is still judged at its own size in both.
    @Test(arguments: [CGSize(width: 200, height: 150), CGSize(width: 100, height: 80)])
    func aCoverEverFlaggedIsJudgedAtItsOwnSizeNotByItsCall(plainSize: CGSize) {
        let t = JudgeTarget.window(number: 10, ownerPID: 500)
        let call = CGRect(x: 0, y: 0, width: 600, height: 400)
        let plain = CGRect(origin: CGPoint(x: 40, y: 40), size: plainSize), flagged = CGRect(x: 300, y: 200, width: 120, height: 90)
        var a = DisplayPipeline.Held(target: t, rel: plain, whole: false, kind: .plain, clean: 0, fromOverload: true)
        a.call = call
        var b = DisplayPipeline.Held(target: t, rel: flagged, whole: false, kind: .plain, clean: 0, fromOverload: true)
        b.call = call; b.everFlagged = true
        let calls = callsFor([a, b])
        let small = plain.width * plain.height * DisplayPipeline.groupShrinksBelow <= call.width * call.height
        #expect(calls.contains { near($0, small ? plain : call) }, "the call that made them, or the plain cover's own box: \(calls)")
        #expect(!calls.contains { near($0, small ? call : plain) }, "not the other: \(calls)")
        #expect(calls.contains { near($0, flagged) }, "the flagged cover at its own size: \(calls)")
    }

    /// A cover that is not wholly inside the call that made it (part of it lies outside that area) is judged on its own:
    /// that call would leave some of its pixels unjudged.
    @Test func aCoverNotWhollyInsideItsCallIsJudgedOnItsOwn() {
        let t = JudgeTarget.window(number: 10, ownerPID: 500)
        let call = CGRect(x: 0, y: 0, width: 350, height: 400)
        let cover = CGRect(x: 300, y: 100, width: 200, height: 100)
        var a = DisplayPipeline.Held(target: t, rel: cover, whole: false, kind: .plain, clean: 0, fromOverload: true)
        a.call = call
        let calls = callsFor([a])
        #expect(!calls.contains { near($0, call) }, "not judged by the call it is not inside: \(calls)")
        #expect(calls.contains { near($0, cover) }, "judged at its own size: \(calls)")
    }
}
