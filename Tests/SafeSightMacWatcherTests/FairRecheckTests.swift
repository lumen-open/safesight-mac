// SPDX-License-Identifier: Apache-2.0
// Step 3b's calls taking turns by kind (`RECHECK_CALLS_TAKE_FAIR_TURNS`), and step 3b leaving half the bucket for new
// pixels (`RECHECK_KEEPS_A_RESERVE_FOR_NEW_PIXELS`), on a screen where a group of covers cannot lift (what is under it
// keeps changing) and takes what the bucket holds at every look, as the twelfth live run showed: a single cover behind it
// given 0 or 1 judgement for minutes, and each change beside the covers made into covers for entries left unjudged.
// Time is simulated; synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct FairRecheckTests {
    static let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))
    static let panel = JudgeTarget.window(number: 90, ownerPID: 900)
    static let dock = JudgeTarget.window(number: 40, ownerPID: 860)
    /// A panel on the right, in front of the Dock's display-sized window (as Notification Center's is on the virtual Mac).
    static var windows: [WindowInfo] {
        [WindowInfo(number: 31, ownerPID: 170, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 90, ownerPID: 900, layer: 21, bounds: CGRect(x: 704, y: 30, width: 320, height: 738)),
         WindowInfo(number: 40, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 60, ownerPID: 415, layer: -2147483625, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))]
    }
    static let panelArea = PixelRect(x: 704, y: 30, w: 320, h: 738)
    static let pageArea = PixelRect(x: 0, y: 40, w: 680, h: 660)
    static let carousel = PixelRect(x: 180, y: 300, w: 200, h: 100)
    /// A strip of four small pictures below the page, beside the page's cover (`flicker`).
    static let strip = PixelRect(x: 40, y: 712, w: 400, h: 48)

    /// The panel's notifications, a page on the left (every picture borderline: never remembered, judged again by every
    /// call, and dear: a round of the page's call costs more than the bucket gets in seconds), and the strip.
    static func pictures() -> [RuleJudge.Picture] {
        var out: [RuleJudge.Picture] = []
        for k in 0..<8 {
            let r = PixelRect(x: 720, y: 50 + 88 * k, w: 288, h: 72)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: k % 2 == 1, id: 100 + k))
        }
        for row in 0..<5 { for c in 0..<4 {
            let r = PixelRect(x: 20 + 165 * c, y: 60 + 128 * row, w: 140, h: 100)
            out.append(.init(rect: r, cost: 12, borderline: true, id: 200 + row * 4 + c))
            // Two lines of text under it, cheap and borderline too: the page's call spends what is left after its dear
            // pictures on them, so little is left over in a look.
            for k in 0..<2 {
                let line = PixelRect(x: 20 + 165 * c, y: 162 + 128 * row + 12 * k, w: 140, h: 10)
                out.append(.init(rect: line, cost: 2, borderline: true, id: 600 + row * 8 + c * 2 + k))
            }
        } }
        for k in 0..<4 {
            let r = PixelRect(x: 48 + 100 * k, y: 716, w: 40, h: 40)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: false, id: 300 + k))
        }
        return out
    }

    /// What shows where the panel was once it closed: desktop icons (borderline) and their names.
    static func underThePanel() -> [RuleJudge.Picture] {
        var out: [RuleJudge.Picture] = []
        for row in 0..<8 { for c in 0..<3 {
            let r = PixelRect(x: 724 + 100 * c, y: 50 + 88 * row, w: 64, h: 64), name = PixelRect(x: 714 + 100 * c, y: 118 + 88 * row, w: 84, h: 14)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: true, id: 400 + row * 3 + c))
            out.append(.init(rect: name, cost: 2 * Detector.pieces(name).count, borderline: false, id: 500 + row * 3 + c))
        } }
        return out
    }

    /// A single cover of the scene: one of the panel's, which closes (judged on its own: its window left the list), or one
    /// over the page made by no call that can be made again (judged on its own: `noCall`).
    enum Single { case gone, noCall }

    struct Outcome {
        var singleLiftedAt: Double?
        var groupLiftedAt: Double?
        var seconds: Double
        /// Judgements made by the group's calls, and by the single cover's, while the page's carousel turned.
        var groupJudgements: Int
        var singleJudgements: Int
        var competingFor: Double
        /// The single cover's own calls while the carousel turned, and those given no more than one judgement.
        var singleCalls = 0
        var singleStarved = 0
        /// Calls other than the group's made over the page's cover (the group's own cover judged by a call of its own).
        var pageOwnCalls = 0
        /// Looks with calls of both kinds: those where the group's call came first, and those where a single cover's did.
        var groupFirst = 0
        var singleFirst = 0
        /// The group's calls while the carousel turned, and those that took its largest cover's round further or counted it.
        var groupCalls: Int
        var groupProgress: Int
        var judgements: Int
        /// Covers made for entries left unjudged where the strip changed, at each of its changes (`flicker`).
        var stripCovers: [Int]
        /// Covers that lifted with fewer than four clean rounds (by what was last seen of them).
        var liftedEarly: [String]
    }

    /// The page's cover (the Dock's window, made for entries its call left unjudged: judged again by that call, a group
    /// call) and a single cover; the carousel on the page turns every 2 s until `competeUntil`, so the page's cover cannot
    /// lift and its call takes what the bucket holds at every look: as many judgements as the look's time allows
    /// (`JUDGE_CALL_WALL`), so with the rule before no single cover's call is made in that look. With `.gone` the panel
    /// closes. The budget comes in at the faster pace while covers settle (`settlingBoost`; `battery`: its usual rate). With
    /// `flicker`, the strip below the page changes every
    /// 3.5 s and changes back 0.1 s later, as the Dock did in the twelfth live run.
    static func run(_ configure: (DisplayPipeline) -> Void, single: Single = .gone, competeUntil: Double = .infinity, limit: Double = 300,
                    flicker: Bool = false, untilGroupLifts: Bool = false, battery: Bool = false) -> Outcome {
        let judge = RuleJudge.vm(pictures: pictures())
        var sim = ScreenSim(display: d, judge: judge, windows: windows)
        configure(sim.p)
        sim.clockEvery = nil
        sim.full()
        _ = sim.settle(limit: 300)
        sim.p.setBudgetShare(0); sim.p.bucket.spend(Int(Register.JUDGEMENT_BURST))
        let page = CGRect(x: pageArea.x, y: pageArea.y, width: pageArea.w, height: pageArea.h)
        sim.p.held.append(DisplayPipeline.Held(target: dock, rel: page, whole: false, kind: .plain, clean: 0, fromOverload: true, call: page))
        let singleRect: CGRect
        switch single {
        case .gone:
            let panelCall = CGRect(x: 0, y: 0, width: 320, height: 738)
            let r = CGRect(x: 16, y: 20, width: 288, height: 72)
            var h = DisplayPipeline.Held(target: panel, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: panelCall)
            h.lastGlobal = r.offsetBy(dx: 704, dy: 30)
            sim.p.held.append(h)
            singleRect = r.offsetBy(dx: 704, dy: 30)
            sim.snap = WindowSnapshot(windows: windows.filter { $0.number != 90 }, time: sim.t)
            judge.pictures = judge.pictures.filter { !$0.rect.intersects(panelArea) } + underThePanel()
        case .noCall:
            let r = CGRect(x: 510, y: 570, width: 160, height: 120)
            sim.p.held.append(DisplayPipeline.Held(target: dock, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true))
            singleRect = r
        }
        sim.p.setBudgetShare(Register.JUDGEMENT_BUDGET)
        if battery { sim.p.energyMode = .battery }
        let t0 = sim.t, j0 = judge.judgements
        sim.change(single == .gone ? panelArea : carousel)
        var out = Outcome(singleLiftedAt: nil, groupLiftedAt: nil, seconds: 0, groupJudgements: 0, singleJudgements: 0, competingFor: 0,
                          groupCalls: 0, groupProgress: 0, judgements: 0, stripCovers: [], liftedEarly: [])
        var last = sim.p.runSerial, nextTurn = t0 + 2, nextFlicker = t0 + 3.5, back: Double?
        var lastFill = -1
        // What was last seen of each cover: its window, place and clean count.
        var seen: [String: Int] = [:]
        func key(_ h: DisplayPipeline.Held) -> String { "\(h.target) \(h.rel)" }
        while sim.t < t0 + limit {
            let competing = sim.t < t0 + competeUntil
            var stripChanged = false
            if competing && sim.t >= nextTurn {
                nextTurn += 2
                sim.change(carousel)
            } else if flicker, let b = back, sim.t >= b {
                back = nil
                sim.change(strip, value: 240)
                stripChanged = true
            } else if flicker && sim.t >= nextFlicker {
                nextFlicker += 3.5; back = sim.t + 0.1
                sim.change(strip, value: 90)
                stripChanged = true
            } else {
                sim.step()
            }
            guard sim.p.runSerial != last else { continue }
            last = sim.p.runSerial
            let calls = sim.p.lastRechecks
            if competing {
                out.competingFor = sim.t - t0
                for c in calls where c.kind == .group && c.entriesOver > 0 {
                    out.groupJudgements += c.spent; out.groupCalls += 1
                    if c.voted || c.fill > lastFill { out.groupProgress += 1 }
                    lastFill = c.voted ? 0 : c.fill
                }
                out.singleJudgements += calls.filter { $0.kind != .group }.map(\.spent).reduce(0, +)
                let own = calls.filter { $0.kind != .group && $0.members == 1 }
                out.singleCalls += own.count
                out.singleStarved += own.filter { $0.budget <= 1 }.count
                out.pageOwnCalls += calls.filter { $0.kind != .group && $0.area == pageArea }.count
                if calls.contains(where: { $0.kind == .group }) && calls.contains(where: { $0.kind != .group }) {
                    if calls[0].kind == .group { out.groupFirst += 1 } else { out.singleFirst += 1 }
                }
            }
            if stripChanged {
                let s = CGRect(x: strip.x, y: strip.y, width: strip.w, height: strip.h)
                out.stripCovers.append(sim.p.held.filter { $0.fromOverload && ($0.lastGlobal ?? .null).intersects(s) }.count)
            }
            // A cover gone from the list with nothing covering its place now lifted: it must have had three clean rounds
            // when last seen (the fourth in the look it lifted; a cover of a window gone from the list, one).
            let now = Dictionary(sim.p.held.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
            let plan = sim.plans.last!.plan
            for (k, c) in seen where now[k] == nil {
                let gone = k.hasPrefix("\(panel)")
                if c < (gone ? 1 : Register.VIDEO_VOTE - 1) && !plan.items.isEmpty { out.liftedEarly.append("\(k): \(c)") }
            }
            seen = Dictionary(sim.p.held.map { (key($0), $0.clean) }, uniquingKeysWith: { a, _ in a })
            if out.singleLiftedAt == nil && !sim.p.held.contains(where: { ($0.lastGlobal ?? .null).intersects(singleRect.insetBy(dx: 2, dy: 2)) && $0.target == (single == .gone ? panel : dock) && $0.rel.width < 400 }) {
                out.singleLiftedAt = sim.t - t0
            }
            if out.groupLiftedAt == nil && !sim.p.held.contains(where: { $0.target == dock && $0.rel == page }) { out.groupLiftedAt = sim.t - t0 }
            if out.singleLiftedAt != nil && (!untilGroupLifts || out.groupLiftedAt != nil) { break }
        }
        out.seconds = sim.t - t0
        out.judgements = judge.judgements - j0
        return out
    }

    static func describe(_ o: Outcome) -> String {
        String(format: "single lifted %@, group lifted %@, over %.0f s: %d judgements; while competing (%.0f s) the group %d (%d calls, %d with progress), the single %d (%d calls, %d given 0 or 1)",
               o.singleLiftedAt.map { String(format: "%.1f s", $0) } ?? "never", o.groupLiftedAt.map { String(format: "%.1f s", $0) } ?? "never",
               o.seconds, o.judgements, o.competingFor, o.groupJudgements, o.groupCalls, o.groupProgress, o.singleJudgements,
               o.singleCalls, o.singleStarved)
    }
    static let before: (DisplayPipeline) -> Void = { $0.fairTurnsForTests = false; $0.reserveForTests = false }
    static let fair: (DisplayPipeline) -> Void = { $0.fairTurnsForTests = true; $0.reserveForTests = false }
    static let reserve: (DisplayPipeline) -> Void = { $0.fairTurnsForTests = false; $0.reserveForTests = true }
    static let both: (DisplayPipeline) -> Void = { $0.fairTurnsForTests = true; $0.reserveForTests = true }

    // MARK: Fair turns

    /// A single cover behind a group that cannot lift. With the rule before, the group's call goes first at every look and
    /// takes what the look's time allows (27 judgements at the virtual Mac's 9 ms), and the single cover's call gets what is
    /// left, mostly nothing: it is served when its turn in the saving line comes (`saverShare`, a quarter of what comes in),
    /// so here it still lifts, later. Taking turns, its call goes first at every other look. Measured (release build):
    /// the panel's cover lifts 11.0 s after the panel closes with the rule before, 7.0 s taking turns; the cover with no call
    /// 5.4 s and 3.5 s. (In the twelfth live run, with dozens of covers in the saving line, the single cover waited minutes;
    /// this scene has one, which is why the rule before lifts it here at all.)
    @Test(arguments: [Single.gone, Single.noCall]) func aSingleCoverBehindAGroupThatCannotLiftLiftsSoonerTakingTurns(_ single: Single) {
        let b = Self.run(Self.before, single: single), f = Self.run(Self.fair, single: single)
        print("fair turns, \(single): rule before: \(Self.describe(b)); turns: \(Self.describe(f))")
        #expect(f.singleLiftedAt != nil && f.singleLiftedAt! <= 30, "turns: \(Self.describe(f))")
        #expect((f.singleLiftedAt ?? .infinity) * 1.25 <= (b.singleLiftedAt ?? .infinity), "turns \(Self.describe(f)); before \(Self.describe(b))")
        #expect(Double(f.singleJudgements) / f.competingFor > Double(b.singleJudgements) / b.competingFor, "the single's share of the judgements grows")
        #expect(f.liftedEarly.isEmpty && b.liftedEarly.isEmpty, "\(f.liftedEarly) \(b.liftedEarly)")
    }

    /// Taking turns changes only the order: in a look where the single covers' calls go first, the page's cover (made by
    /// the group's call) is judged only by the group's call, as when the group goes first, never by a call of its own.
    /// The cover with no call stands inside the page's cover, of the same window: its turn never reaches the page's cover
    /// as the larger cover holding it (`container`).
    @Test func takingTurnsTheGroupsCoverIsJudgedOnlyByItsGroupsCall() {
        let inside = Self.run(Self.fair, single: .noCall, competeUntil: 30, limit: 40)
        #expect(inside.singleFirst > 0, "\(Self.describe(inside))")
        #expect(inside.pageOwnCalls == 0, "the page's cover judged by \(inside.pageOwnCalls) calls of a single cover")
        let f = Self.run(Self.fair, single: .gone, competeUntil: 30, limit: 40)
        #expect(f.singleCalls > 0 && f.groupCalls > 0, "\(Self.describe(f))")
        #expect(f.pageOwnCalls == 0, "the page's cover judged by \(f.pageOwnCalls) calls of a single cover")
        // The kinds take turns: each goes first in about half the looks that have both (the call saving up that can be
        // served now goes first whatever its kind, so not exactly half). With the rule before, the group always first.
        let both = f.groupFirst + f.singleFirst
        #expect(both >= 8 && f.groupFirst * 4 >= both && f.singleFirst * 4 >= both, "group first \(f.groupFirst), single first \(f.singleFirst)")
        let b = Self.run(Self.before, single: .gone, competeUntil: 30, limit: 40)
        #expect(b.singleFirst == 0 && b.groupFirst > 0, "rule before: group first \(b.groupFirst), single first \(b.singleFirst)")
    }

    /// The group is not starved in return: while the carousel turns it still gets at least a third of what it got with the
    /// rule before and its round still moves on, and once the carousel stops it lifts within 10 s of the rule before.
    @Test(arguments: [Single.gone, Single.noCall]) func theGroupStillMakesProgressAndLiftsSoonAfter(_ single: Single) {
        let b = Self.run(Self.before, single: single, competeUntil: 60, untilGroupLifts: true)
        let f = Self.run(Self.fair, single: single, competeUntil: 60, untilGroupLifts: true)
        print("fair turns, group, \(single): rule before: \(Self.describe(b)); turns: \(Self.describe(f))")
        #expect(f.groupProgress > 0)
        #expect(f.groupJudgements * 3 >= b.groupJudgements, "group judgements while competing: \(f.groupJudgements) against \(b.groupJudgements)")
        #expect(b.groupLiftedAt != nil && f.groupLiftedAt != nil)
        #expect((f.groupLiftedAt ?? .infinity) <= (b.groupLiftedAt ?? 0) + 10, "turns \(Self.describe(f)); before \(Self.describe(b))")
        #expect(Double(f.judgements) / f.seconds <= Double(b.judgements) / b.seconds + Register.JUDGEMENT_BURST / f.seconds,
                "no more judgements a second: \(f.judgements) in \(f.seconds) s against \(b.judgements) in \(b.seconds) s")
        #expect(f.liftedEarly.isEmpty, "\(f.liftedEarly)")
    }

    // MARK: The reserve for new pixels

    /// The strip beside the page's cover changes every 3.5 s and changes back 0.1 s later while the page's cover takes what
    /// the bucket holds. Measured (the switch is off): the covers standing over the strip at its changes, on average, 8.25
    /// with the rule before and 4.5 with the reserve alone; with turns, 5.7 without the reserve and 6.7 with it. The reserve
    /// helps only without turns here, and not by the factor it was built for. Held whatever the switch: no cover lifts on
    /// fewer than four clean rounds, and no more is judged a second.
    @Test func aChangeBesideTheCoversWithAndWithoutTheReserve() {
        for (name, rule, ruleBefore) in [("reserve alone", Self.reserve, Self.before), ("with turns", Self.both, Self.fair)] {
            let b = Self.run(ruleBefore, single: .noCall, limit: 120, flicker: true, untilGroupLifts: true)
            let r = Self.run(rule, single: .noCall, limit: 120, flicker: true, untilGroupLifts: true)
            let mb = Double(b.stripCovers.reduce(0, +)) / Double(max(1, b.stripCovers.count))
            let mr = Double(r.stripCovers.reduce(0, +)) / Double(max(1, r.stripCovers.count))
            print("reserve (\(name)): covers at the strip a change, rule before \(mb) (\(b.stripCovers.prefix(12))), reserve \(mr) (\(r.stripCovers.prefix(12))); judgements \(b.judgements) against \(r.judgements) in \(b.seconds) and \(r.seconds) s")
            #expect(mb >= 1, "\(name): the rule before covers the strip's changes: \(b.stripCovers)")
            #expect(r.liftedEarly.isEmpty && b.liftedEarly.isEmpty, "\(r.liftedEarly) \(b.liftedEarly)")
            #expect(Double(r.judgements) / r.seconds <= Double(b.judgements) / b.seconds + Register.JUDGEMENT_BURST / r.seconds,
                    "\(name): no more judgements a second: \(r.judgements) in \(r.seconds) s against \(b.judgements) in \(b.seconds) s")
        }
    }

    /// With the reserve, step 3b never gives a call more than what the bucket held above the reserve when the look began,
    /// but for the call first in line for a saving, served as before (`recheckAvailable`). With the rule before, a call is
    /// given what the bucket holds.
    @Test(arguments: [false, true]) func stepThreeBSpendsOnlyWhatLiesAboveTheReserve(before: Bool) {
        let judge = RuleJudge.vm(pictures: Self.pictures())
        var sim = ScreenSim(display: Self.d, judge: judge, windows: Self.windows)
        sim.p.reserveForTests = !before
        sim.clockEvery = nil
        sim.full()
        _ = sim.settle(limit: 300)
        let page = CGRect(x: Self.pageArea.x, y: Self.pageArea.y, width: Self.pageArea.w, height: Self.pageArea.h)
        sim.p.held.append(DisplayPipeline.Held(target: Self.dock, rel: page, whole: false, kind: .plain, clean: 0, fromOverload: true, call: page))
        sim.p.held.append(DisplayPipeline.Held(target: Self.dock, rel: CGRect(x: 510, y: 570, width: 160, height: 120), whole: false, kind: .plain, clean: 0, fromOverload: true))
        sim.p.bucket.spend(Int(Register.JUDGEMENT_BURST))
        var last = sim.p.runSerial, looks = 0, over = 0
        let t0 = sim.t
        var next = t0 + 2
        while sim.t < t0 + 60 {
            let changing = sim.t >= next
            if changing { next += 2 }
            var b = sim.p.bucket
            b.refill(now: sim.t)
            let start = Int(b.tokens), saverCost = sim.p.nextSaver.flatMap { sim.p.saving[$0]?.cost }
            if changing { sim.change(Self.carousel) } else { sim.step() }
            guard sim.p.runSerial != last else { continue }
            last = sim.p.runSerial
            guard !sim.p.lastRechecks.isEmpty else { continue }
            looks += 1
            let floor = max(0, start - DisplayPipeline.recheckReserve)
            over += sim.p.lastRechecks.filter { $0.budget > floor && $0.budget != saverCost }.count
        }
        #expect(looks > 20)
        if before {
            #expect(over > 0, "the rule before gives calls what lies below the reserve")
        } else {
            #expect(over == 0, "\(over) calls in \(looks) looks given more than what lay above the reserve")
        }
    }

    // MARK: The switches (all off)

    /// All three switches are off (docs/STEP-1-STATUS.md says why): step 3b's group calls go first, it takes what the
    /// bucket holds, and its calls judge in the detector's usual order.
    @Test func theSwitchesAreOff() {
        #expect(!Register.RECHECK_CALLS_TAKE_FAIR_TURNS && !Register.RECHECK_KEEPS_A_RESERVE_FOR_NEW_PIXELS)
        #expect(!Register.RECHECK_JUDGES_OVER_COVERS_FIRST)
        let p = DisplayPipeline(display: Self.d, judger: RuleJudge(pictures: []), budgetShare: 40, ignoredPIDs: [])
        #expect(!p.overCoversFirst && !p.fairTurns && !p.keepsReserve)
    }
}
