// SPDX-License-Identifier: Apache-2.0
// Covers of a window that left the window list (a panel that closed while what it showed waited to lift), judged again
// while another cover takes the budget at every look, at the budget's usual rate (`GONE_WINDOW_COVERS_TAKE_TURNS`).
// The eleventh live run showed it: about 100 calls a second for such covers for minutes, nearly all given 0 or 1
// judgement, the bucket at 0 or 1, and the covers still up after four minutes. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct GoneWindowCoversTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))
    static let panel = JudgeTarget.window(number: 90, ownerPID: 900)
    static let dock = JudgeTarget.window(number: 40, ownerPID: 860)
    /// A panel on the right, in front of the Dock's display-sized window (as Notification Center's is on the virtual Mac).
    var windows: [WindowInfo] {
        [WindowInfo(number: 31, ownerPID: 170, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 90, ownerPID: 900, layer: 21, bounds: CGRect(x: 704, y: 30, width: 320, height: 738)),
         WindowInfo(number: 40, ownerPID: 860, layer: 20, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 60, ownerPID: 415, layer: -2147483625, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))]
    }
    let panelArea = PixelRect(x: 704, y: 30, w: 320, h: 738)
    let pageArea = PixelRect(x: 0, y: 40, w: 680, h: 660)
    let carousel = PixelRect(x: 180, y: 300, w: 200, h: 100)

    /// The panel's notifications, and a page on the left, every other picture on it borderline (never remembered).
    func pictures() -> [RuleJudge.Picture] {
        var out: [RuleJudge.Picture] = []
        for k in 0..<8 {
            let r = PixelRect(x: 720, y: 50 + 88 * k, w: 288, h: 72)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: k % 2 == 1, id: 100 + k))
        }
        for row in 0..<5 { for c in 0..<4 {
            let r = PixelRect(x: 20 + 165 * c, y: 60 + 128 * row, w: 140, h: 100)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: (row + c) % 2 == 1, id: 200 + row * 4 + c))
        } }
        return out
    }

    /// What shows where the panel was once it closed: desktop icons and their names, the icons all borderline.
    func underThePanel() -> [RuleJudge.Picture] {
        var out: [RuleJudge.Picture] = []
        for row in 0..<8 { for c in 0..<3 {
            let r = PixelRect(x: 724 + 100 * c, y: 50 + 88 * row, w: 64, h: 64), name = PixelRect(x: 714 + 100 * c, y: 118 + 88 * row, w: 84, h: 14)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: true, id: 400 + row * 3 + c))
            out.append(.init(rect: name, cost: 2 * Detector.pieces(name).count, borderline: false, id: 500 + row * 3 + c))
        } }
        return out
    }

    struct Outcome {
        var liftedAt: Double?, seconds: Double
        /// Calls made for the panel's covers, and of those how many could afford no entry.
        var calls: Int, short: Int
        /// All judgements made, and those made for the panel's covers, from the panel's closing until its covers lifted.
        var judgements: Int, goneJudgements: Int
        /// The most covers left out at once, and the panel's covers.
        var leftOutMost = 0, covers = 0
        var rate: Double { Double(judgements) / max(seconds, 1) }
    }

    /// The seventh live run's launch with Notification Center's window leaving, replayed: that window's display-sized
    /// cover fills its round from calls given 0 or 1 judgement that find entries Safari's calls just judged. With the turns
    /// it is under half covered within 5 s of the rule before (measured 77.7 s against 75.3 s).
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func theLaunchWithNotificationCenterLeavingTakesAboutAsLong() {
        let turns = LiveReplayRunSevenTests.launch(notificationCenterLeaves: true)
        let before = LiveReplayRunSevenTests.launch(beforeGoneTurns: true, notificationCenterLeaves: true)
        #expect(turns <= before + 5, "under half covered from \(turns) s, against \(before) s with the rule before")
    }

    /// The panel's covers, made for entries its call left unjudged: one over the whole panel (with `whole`) and `n` over its
    /// notifications (the first eight whole, the rest a quarter of one each, overlapping them), and `extra` (the panel's
    /// coordinates); with `competing`, a cover over the page, made the same way, whose carousel turns every 2 s (until
    /// `competeUntil` after the panel closed) so that it never lifts and its call takes what the bucket holds at every
    /// look. Then the panel closes, what was under it shows (with `under`), and the budget comes in at its usual rate
    /// (`.battery`: no faster pace while covers settle, as once nothing has made progress for a while). `each` sees the
    /// pipeline after every look, with the seconds since the panel closed, and may change the screen; true stops the run.
    static func run(before: Bool, n: Int = 16, competing: Bool = true, competeUntil: Double = .infinity, limit: Double = 300,
                    whole: Bool = true, extra: [CGRect] = [], under: [RuleJudge.Picture] = [],
                    each: (inout ScreenSim, Double) -> Bool = { _, _ in false }) -> Outcome {
        let u = GoneWindowCoversTests()
        let judge = RuleJudge.vm(pictures: u.pictures())
        var sim = ScreenSim(display: u.d, judge: judge, windows: u.windows)
        sim.p.rulesBeforeGoneTurns = before
        sim.clockEvery = nil
        sim.full()
        _ = sim.settle(limit: 300)
        sim.p.setBudgetShare(0); sim.p.bucket.spend(Int(Register.JUDGEMENT_BURST))
        let panelCall = CGRect(x: 0, y: 0, width: 320, height: 738)
        var rects = whole ? [panelCall] : []
        for k in 0..<n {
            let note = k % 8, part = k / 8
            rects.append(CGRect(x: 16 + CGFloat(part % 4) * 72, y: 20 + 88 * CGFloat(note), width: part == 0 ? 288 : 72, height: 72))
        }
        for r in rects + extra {
            var h = DisplayPipeline.Held(target: Self.panel, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: panelCall)
            h.lastGlobal = r.offsetBy(dx: 704, dy: 30)
            sim.p.held.append(h)
        }
        if competing {
            let r = CGRect(x: u.pageArea.x, y: u.pageArea.y, width: u.pageArea.w, height: u.pageArea.h)
            sim.p.held.append(DisplayPipeline.Held(target: Self.dock, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: r))
        }
        sim.snap = WindowSnapshot(windows: u.windows.filter { $0.number != 90 }, time: sim.t)
        sim.p.setBudgetShare(Register.JUDGEMENT_BUDGET)
        sim.p.energyMode = .battery
        let gone = sim.t
        judge.pictures = judge.pictures.filter { !$0.rect.intersects(u.panelArea) } + u.underThePanel() + under
        let j0 = judge.judgements
        sim.change(u.panelArea)
        var calls = 0, short = 0, goneJudgements = 0, lifted: Double?, leftOutMost = 0
        var last = sim.p.runSerial, nextTurn = gone + 2
        while sim.t < gone + limit {
            if competing && sim.t < gone + competeUntil && sim.t >= nextTurn {
                nextTurn += 2
                sim.change(u.carousel)
            } else {
                sim.step()
            }
            if sim.p.runSerial != last {
                last = sim.p.runSerial
                let own = sim.p.lastRechecks.filter { $0.kind != .group && $0.reason == .missing }
                calls += own.count; short += own.filter(\.short).count; goneJudgements += own.map(\.spent).reduce(0, +)
                leftOutMost = max(leftOutMost, sim.p.goneIdle.count)
                if each(&sim, sim.t - gone) { break }
            }
            if !sim.p.held.contains(where: { $0.target == Self.panel }) { lifted = sim.t - gone; break }
        }
        let out = Outcome(liftedAt: lifted, seconds: sim.t - gone, calls: calls, short: short, judgements: judge.judgements - j0,
                          goneJudgements: goneJudgements, leftOutMost: leftOutMost, covers: rects.count + extra.count)
        print("gone window (\(before ? "rule before" : "turns"), \(rects.count + extra.count) covers\(competing ? ", competing" : "")): lifted \(lifted.map { String(format: "%.1f s", $0) } ?? "never") after it closed, \(calls) calls for its covers (\(short) could afford no entry), \(out.goneJudgements) judgements for them, \(out.judgements) in all over \(String(format: "%.0f", out.seconds)) s; held \(sim.p.heldLines.prefix(4))")
        return out
    }

    /// With the rule before, the panel's covers are still up five minutes after it closed: each look gives every one of
    /// them what the bucket holds once the page's call has taken its share (0 or 1 judgement, nearly every time), and what
    /// is set aside for calls saving up goes round all of them an entry at a time.
    @Test func beforeTheTurnsAGoneWindowsCoversStayUp() {
        let o = Self.run(before: true)
        #expect(o.liftedAt == nil, "still up after \(o.seconds) s")
        #expect(o.short * 10 >= o.calls * 9, "nearly every call could afford no entry: \(o.short) of \(o.calls)")
    }

    /// Taking turns, they all lift within two and a half minutes (three and a half with 33 covers, which the rule before
    /// lifts sooner, at 139 s), with a tenth of the calls a second or fewer, and no more judgements a second than the rule
    /// before made (what is set aside for the turn comes out of the bucket). What is kept about the covers left out stays
    /// within one entry for each of them.
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS), arguments: [8, 16, 32])
    func aGoneWindowsCoversAllLiftInBoundedTime(n: Int) {
        let o = Self.run(before: false, n: n)
        let bound: Double = n <= 16 ? 150 : 210
        #expect(o.liftedAt != nil && o.liftedAt! <= bound, "all lifted within \(bound) s: \(o.liftedAt.map { "\($0) s" } ?? "never")")
        #expect(Double(o.judgements) <= Register.JUDGEMENT_BUDGET * o.seconds + Register.JUDGEMENT_BURST,
                "no more than the budget's rate: \(o.judgements) judgements in \(o.seconds) s")
        #expect(o.leftOutMost <= o.covers, "\(o.leftOutMost) left out at once, of \(o.covers) covers")
        let before = Self.run(before: true, n: n, limit: o.seconds)
        #expect(Double(o.calls) / o.seconds * 10 <= Double(before.calls) / before.seconds,
                "far fewer calls a second for them: \(o.calls) in \(o.seconds) s against \(before.calls) in \(before.seconds) s")
        #expect(Double(o.judgements) <= before.rate * o.seconds + Register.JUDGEMENT_BURST,
                "no more judgements a second: \(o.judgements) in \(o.seconds) s against \(before.judgements) in \(before.seconds) s")
    }

    /// With nothing else waiting but what the panel's closing left, they lift in bounded time too.
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func withNothingElseWaitingTheyLiftInBoundedTime() {
        let o = Self.run(before: false, competing: false), before = Self.run(before: true, competing: false)
        #expect(o.liftedAt != nil && o.liftedAt! <= 120, "\(o.liftedAt ?? -1) s (rule before \(before.liftedAt ?? -1) s)")
    }

    /// Once the page's carousel stops, 40 s after the panel closed, the bucket fills again: the covers left out are judged
    /// a turn at a time with what was set aside and what the bucket holds, and lift within 5 s of the rule before or
    /// sooner (measured: 66.0 s against 136.8 s).
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func onceTheBudgetIsPlentifulAgainTheyLiftAsBefore() {
        var larger = 0
        let o = Self.run(before: false, competeUntil: 40) { sim, _ in
            let g = sim.p.lastGone
            if let b = g.turnBudget, b > max(g.turnNeed ?? 0, DisplayPipeline.recheckFloor) { larger += 1 }
            return false
        }
        let before = Self.run(before: true, competeUntil: 40)
        #expect(o.liftedAt != nil && before.liftedAt != nil)
        #expect((o.liftedAt ?? .infinity) <= (before.liftedAt ?? 0) + 5, "turns \(o.liftedAt ?? -1) s against \(before.liftedAt ?? -1) s")
        #expect(larger > 0, "a turn's call is given what the bucket holds, not only what it needs")
    }

    /// A notification's cover left out and not holding the turn, the topmost (its call's area: frame pixels, the display at 1x).
    static func noteCover(_ p: DisplayPipeline) -> DisplayPipeline.CallKey? {
        p.goneIdle.filter { $0.key.area.w == 288 && $0.key.area.h == 72 && $0.key != p.goneTurn }
            .map(\.key).min { $0.area.y < $1.area.y }
    }
    /// Paints `rects` and sends them in one frame, the bucket full.
    static func paint(_ sim: inout ScreenSim, _ rects: [PixelRect]) {
        for r in rects {
            for y in r.y..<r.maxY { for x in r.x..<r.maxX { sim.img.pixels[(y * sim.img.width + x) * 4] = 7 } }
            sim.judge.change(r)
        }
        sim.p.bucket.give(Register.JUDGEMENT_BURST)
        sim.frame(changed: rects)
    }
    /// After `act` (at a notification cover left out), whether that cover's call is the next of its calls, before its turn.
    static func judgedAgainBeforeItsTurn(_ act: @escaping (inout ScreenSim, DisplayPipeline.CallKey) -> Void) -> (asked: Bool, ownCall: Bool) {
        var key: DisplayPipeline.CallKey?, at = 0.0, result: Bool?
        func look(_ p: DisplayPipeline, _ k: DisplayPipeline.CallKey) -> Bool? {
            p.lastRechecks.first { $0.area == k.area }.map { !$0.turn }
        }
        _ = Self.run(before: false, n: 8, limit: 150, whole: false) { sim, t in
            if let k = key {
                if let r = look(sim.p, k) { result = r; return true }
                return t > at + 5
            }
            guard t > 20, let k = noteCover(sim.p) else { return false }
            key = k; at = t
            act(&sim, k)
            if let r = look(sim.p, k) { result = r; return true }
            return false
        }
        return (key != nil, result ?? false)
    }

    /// A cover left out is judged again before its turn once another call judges an entry inside it: the screen changes
    /// just above and just below one notification's place (not under its cover), and the call over that change judges the
    /// icons under the cover, which its own call then finds.
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func aCoverLeftOutIsJudgedAgainOnceACallJudgesInsideIt() {
        let r = Self.judgedAgainBeforeItsTurn { sim, k in
            Self.paint(&sim, [PixelRect(x: 712, y: k.area.y - 16, w: 300, h: 16), PixelRect(x: 712, y: k.area.maxY, w: 300, h: 16)])
        }
        #expect(r.asked && r.ownCall, "left out: \(r.asked); judged again on its own before its turn: \(r.ownCall)")
    }

    /// A cover left out is judged again before its turn once what it hides changes, even when no call judged an entry
    /// inside it (the change reaches a little past it, and nothing under it is a picture).
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func aCoverLeftOutIsJudgedAgainOnceWhatItHidesChanges() {
        let r = Self.judgedAgainBeforeItsTurn { sim, k in
            sim.judge.pictures.removeAll { $0.rect.intersection(k.area) == $0.rect }
            Self.paint(&sim, [PixelRect(x: k.area.x - 10, y: k.area.y - 10, w: k.area.w + 20, h: k.area.h + 20)])
        }
        #expect(r.asked && r.ownCall, "left out: \(r.asked); judged again on its own before its turn: \(r.ownCall)")
    }

    /// The cover whose turn it is keeps it after a call that could afford no entry (its last call's need had been less
    /// than what it now holds), and is judged once what it now needs is set aside.
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func theTurnStaysAfterACallThatCouldAffordNoEntry() {
        // A thin strip at the panel's top: its whole pass is its only entry, 42 judgements.
        let strip = CGRect(x: 16, y: 2, width: 256, height: 8), area = PixelRect(x: 720, y: 32, w: 256, h: 8)
        var told = false, shortTurn: Bool?, kept: Bool?, judgedLater = false
        _ = Self.run(before: false, n: 8, limit: 150, extra: [strip]) { sim, _ in
            let k = DisplayPipeline.CallKey(target: Self.panel, area: area)
            if !told {
                guard sim.p.goneTurn == k, (sim.p.goneNeed[k] ?? 0) > DisplayPipeline.recheckFloor, sim.p.lastGone.turnBudget == nil else { return false }
                sim.p.goneNeed[k] = DisplayPipeline.cheapestEntry
                told = true
                return false
            }
            if shortTurn == nil, let c = sim.p.lastRechecks.first(where: { $0.area == area && $0.turn }) {
                shortTurn = c.short
                kept = sim.p.goneTurn == k
                return !c.short
            }
            if shortTurn == true, sim.p.lastRechecks.contains(where: { $0.area == area && $0.turn && !$0.short }) { judgedLater = true; return true }
            return false
        }
        #expect(told && shortTurn == true, "the strip's turn came, and its call could afford no entry: \(told), \(String(describing: shortTurn))")
        #expect(kept == true, "it kept the turn")
        #expect(judgedLater, "and was judged in it once what it needs was set aside")
    }

    /// A turn passes after `goneTurnLongest` even when what it waits for is not yet set aside: a cover whose only entry
    /// costs more than ten seconds' share (a thin strip at the panel's foot, 2 points tall, its whole pass 170 judgements)
    /// holds the turn for 10 s, not until its share is set aside. One whose only entry would take more than half of
    /// `JUDGING_STALL` (1 point tall, 342 judgements) gives the turn up at once.
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS), arguments: [2, 1])
    func aTurnPassesAfterTenSeconds(stripHeight: Int) {
        let strip = CGRect(x: 16, y: 730, width: 256, height: CGFloat(stripHeight)), area = PixelRect(x: 720, y: 760, w: 256, h: stripHeight)
        var longest = 0.0, stripLongest = 0.0, leftOut = false
        _ = Self.run(before: false, n: 8, limit: 120, extra: [strip]) { sim, _ in
            if sim.p.goneIdle.keys.contains(where: { $0.area == area }) { leftOut = true }
            if let k = sim.p.goneTurn {
                longest = max(longest, sim.t - sim.p.goneTurnSince)
                if k.area == area { stripLongest = max(stripLongest, sim.t - sim.p.goneTurnSince) }
            }
            return false
        }
        #expect(leftOut, "the strip's cover was left out")
        #expect(longest <= DisplayPipeline.goneTurnLongest + 2, "no turn held longer than \(DisplayPipeline.goneTurnLongest) s and a look: \(longest) s")
        if stripHeight == 2 {
            #expect(stripLongest >= DisplayPipeline.goneTurnLongest - 1, "the strip's cover held the turn, waiting: \(stripLongest) s")
        } else {
            #expect(stripLongest < 1, "the strip's cover gave the turn up at once: held \(stripLongest) s")
        }
    }

    /// What is set aside for the turn never stays above what the turn waits for (or two calls' floor): the rest goes back
    /// to the bucket at the next look (here a reserve left far larger, as by a dearer turn before).
    @Test(.enabled(if: Register.GONE_WINDOW_COVERS_TAKE_TURNS)) func whatIsSetAsideStaysWithinWhatTheTurnNeeds() {
        var set = false, after: Double?, cap = 0.0
        _ = Self.run(before: false, n: 8, limit: 120) { sim, _ in
            if set { after = sim.p.goneReserve; return true }
            guard let k = sim.p.goneTurn, (sim.p.goneNeed[k] ?? 0) <= DisplayPipeline.recheckFloor else { return false }
            cap = Double(max(2 * DisplayPipeline.recheckFloor, sim.p.goneNeed[k] ?? 0))
            sim.p.goneReserve = 300
            set = true
            return false
        }
        #expect(set && after != nil && after! <= cap, "set aside after the next look: \(after ?? -1), at most \(cap)")
    }
}
