// SPDX-License-Identifier: Apache-2.0
// The twelfth live run's start page, replayed (`LiveReplay`): run 7's launch with Safari, and a strip of the Dock that
// changes every 3.5 s and changes back 0.1 s later (twelfth run: 52 to 63 such pairs in 200 s, from 70 to 90 s after
// launch on), under covers, with the budget spent at every look. The switches of step 3b, each alone and together
// (`RECHECK_CALLS_TAKE_FAIR_TURNS`, `RECHECK_KEEPS_A_RESERVE_FOR_NEW_PIXELS`, `RECHECK_JUDGES_OVER_COVERS_FIRST`, all
// off), and what they cost the other replays. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct FairRecheckReplayTests {
    enum Rules: String, CaseIterable, CustomStringConvertible {
        case before, fair, reserve, both, overFirst, all
        var description: String { rawValue }
    }
    static func configure(_ p: DisplayPipeline, _ r: Rules) {
        p.fairTurnsForTests = r == .fair || r == .both || r == .all
        p.reserveForTests = r == .reserve || r == .both || r == .all
        p.overCoversFirstForTests = r == .overFirst || r == .all
    }

    /// Two Dock icons and the boxes the finder draws around them (frame pixels).
    static let flick = PixelRect(x: 1080, y: 1416, w: 200, h: 100)

    struct Flicker: CustomStringConvertible {
        var underHalf: Double?
        var mean: Double
        var at300: Double
        var judgements: Int
        var every30: [Double]
        var description: String {
            String(format: "under half %@, covered on average %.3f from 150 to 300 s, %.3f at 300 s, %d judgements; every 30 s: %@",
                   underHalf.map { String(format: "%.1f s", $0) } ?? "never", mean, at300, judgements,
                   every30.map { String(format: "%.3f", $0) }.joined(separator: " "))
        }
    }

    /// Run 7's launch (Safari behind Finder, Notification Center's and the Dock's display-sized windows), session 2's
    /// changes as logged, and from 70 s the Dock's strip changing every 3.5 s and changing back 0.1 s later.
    static func dockFlicker(_ rules: Rules, flicker: Bool = true, until: Double = 300) -> Flicker {
        let r = LiveReplay(windows: LiveReplayRunSevenTests.windows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10))
        configure(r.p, rules)
        var changes = VMSixTrace.changes(VMSixTrace.sessionTwo)
        if flicker {
            var t = 70.0
            while t < until { changes += [ReplayChange(t: t, rects: [flick], state: 7_777), ReplayChange(t: t + 0.1, rects: [flick], state: 0)]; t += 3.5 }
        }
        r.start()
        r.run(until: until, changes: changes.sorted { $0.t < $1.t })
        let late = r.records.filter { $0.t >= 150 && $0.t < until }
        return Flicker(underHalf: r.records.first { $0.share < 0.5 }?.t, mean: late.map(\.share).reduce(0, +) / Double(max(1, late.count)),
                       at300: r.shareAt(until), judgements: r.records.map(\.judgements).reduce(0, +),
                       every30: stride(from: 30.0, through: until, by: 30).map { r.shareAt($0) })
    }

    /// The start page of the twelfth live run, replayed: the display stays 96% covered from 150 to 300 s with the rules
    /// before (under 1% without the strip's changes), and as much with the first two switches on (they do not reach what
    /// keeps it covered); with them no more is covered on average, and no more is judged.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with -c release"))
    func theDocksFlickerUnderCoversCoversNoMoreWithBothSwitches() {
        let b = Self.dockFlicker(.before), both = Self.dockFlicker(.both)
        print("Dock flicker, rules before: \(b)")
        print("Dock flicker, both switches: \(both)")
        #expect(both.mean <= b.mean + 0.005, "covered on average: \(both.mean) against \(b.mean)")
        #expect(Double(both.judgements) <= Double(b.judgements) * 1.02 + Register.JUDGEMENT_BURST, "judgements: \(both.judgements) against \(b.judgements)")
    }

    // MARK: Measurements for docs/STEP-1-STATUS.md (FAIR_MEASURE=1, release build)

    static var measuring: Bool { ProcessInfo.processInfo.environment["FAIR_MEASURE"] != nil && !LiveReplayTests.unoptimised }

    static func launch(_ rules: Rules, notificationCenterLeaves: Bool) -> (half: Double, judgements: Int) {
        let r = LiveReplay(windows: LiveReplayRunSevenTests.windows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10))
        configure(r.p, rules)
        var changes = VMSixTrace.changes(VMSixTrace.sessionTwo)
        if notificationCenterLeaves { changes.append(ReplayChange(t: 12.4, rects: [], windows: LiveReplayRunSevenTests.windowsAtTheEnd)); changes.sort { $0.t < $1.t } }
        r.start()
        r.run(until: 240, changes: changes)
        return (r.records.first { $0.share < 0.5 }?.t ?? .infinity, r.records.map(\.judgements).reduce(0, +))
    }

    static func sessionTwo(_ rules: Rules, borderlineEvery: Int, textRows: Int) -> Double {
        let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: borderlineEvery, textRows: textRows))
        configure(r.p, rules)
        r.start()
        r.run(until: 120, changes: VMSixTrace.changes(VMSixTrace.sessionTwo))
        return r.records.first { $0.share < 0.5 }?.t ?? .infinity
    }

    static func busyD(_ rules: Rules) -> (half: Double, judgements: Int) {
        let area = PixelRect(x: 32, y: 180, w: 1920, h: 1220)
        let page = ReplayPage.thumbnails(area: area, height: 8000, borderlineEvery: 10)
        let r = LiveReplay(windows: LiveReplayRunSevenTests.windowsAtTheEnd, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10).filter { !$0.rect.intersects(area) })
        configure(r.p, rules)
        r.judge.msPerJudgement = 13.6; r.judge.finderMsPer10kPixels = 0.4
        r.page = page; r.showPage(page, offset: 0)
        let s = r.settle(), t0 = s + 20, stop = t0 + 120
        r.run(until: stop + 150, changes: page.scrolling(from: t0, to: stop))
        let half = r.records.first { $0.t >= stop && $0.share < 0.5 }.map { $0.t - stop } ?? .infinity
        return (half, r.records.filter { $0.t >= stop }.map(\.judgements).reduce(0, +))
    }

    static func canvasE(_ rules: Rules) -> (mean: Double, clear: Double) {
        let safari = PixelRect(x: 0, y: 180, w: 2048, h: 1236), canvas = PixelRect(x: 120, y: 260, w: 1800, h: 1012)
        let r = LiveReplay(windows: LiveReplayRunSevenTests.windowsAtTheEnd, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10).filter { !$0.rect.intersects(safari) })
        configure(r.p, rules)
        r.judge.msPerJudgement = 13.6
        r.canvas = ReplayCanvas(area: canvas)
        let s = r.settle(), t0 = s + 5, stop = t0 + 31
        var changes = [ReplayChange(t: t0, rects: [safari])]
        var t = t0 + 1
        while t < stop { changes.append(ReplayChange(t: t, rects: [canvas], canvasFrame: true)); t += 1.0 / 30 }
        r.run(until: stop + 30, changes: changes)
        let during = r.records.filter { $0.t >= t0 + 5 && $0.t < stop }
        return (during.map(\.share).reduce(0, +) / Double(max(1, during.count)), r.clearFrom(stop).map { $0 - stop } ?? .infinity)
    }

    static func strip(_ rules: Rules) -> (first: Double, later: Double, cpu: Double) {
        let r = LiveReplay(windows: VMSixScreen.sessionOneWindows, pictures: VMSixScreen.pictures(safari: false, borderlineEvery: 0))
        configure(r.p, rules)
        let s = r.settle(), t0 = s + 5
        r.run(until: t0 + 140, changes: LiveReplayTests.stripFrames(from: t0, states: nil))
        return (r.records.filter { $0.t >= t0 && $0.t < t0 + 60 }.map(\.earlyShare).max() ?? 1,
                r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 1, r.judgingCPU(t0 + 5, t0 + 140))
    }

    static func minute(_ rules: Rules) -> (held: Double, judgements: Int) {
        let r = LiveReplay(windows: LiveReplayRunSevenTests.windows, pictures: VMSixScreen.pictures(safari: true) + LiveReplayRunSevenTests.clockLetters)
        configure(r.p, rules)
        let s = r.settle(), at = s + 40
        r.run(until: at + 30, changes: [ReplayChange(t: at, rects: [PixelRect(x: 1952, y: 0, w: 32, h: 64)])])
        return ((r.records.last { $0.held > 0 }?.t ?? at) - at, r.judge.judgements)
    }

    static func pageSim(_ rules: Rules) -> (half: Double?, clear: Double?, judgements: Int) {
        let u = UsableCoversTests()
        var sim = u.pageSim()
        configure(sim.p, rules)
        sim.full()
        _ = sim.settle(limit: 400)
        let open = sim.t
        sim.scroll(by: 0)
        var dir = 8
        while sim.t < open + 60 {
            if sim.offset + dir > 3000 - u.pageView.h || sim.offset + dir < 0 { dir = -dir }
            sim.scroll(by: dir)
        }
        let stop = sim.t, j0 = sim.judge.judgements
        var half: Double?
        while sim.t < stop + 600 {
            sim.step()
            if half == nil && LiveReplay.share(sim.plans.last!.plan) < 0.5 { half = sim.t - stop }
            if sim.drawsNothing(sim.plans.last!.plan) && !sim.p.needsAnotherLook { break }
        }
        return (half, sim.drawsNothing(sim.plans.last!.plan) ? sim.t - stop : nil, sim.judge.judgements - j0)
    }

    /// `LiveReplayTests.newPicturesAreCoveredInTimeWhileTheScreenSettles` with its four flagged pictures appearing at 20
    /// offsets (0 to 0.95 s, by 0.05 s) from its times: how long after its frame each was first covered.
    static func newPictures(_ rules: Rules) -> (median: Double, p90: Double, max: Double, over: Int, n: Int) {
        var all: [Double] = []
        for off in stride(from: 0.0, to: 1.0, by: 0.05) {
            let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 0))
            configure(r.p, rules)
            r.start()
            var c = VMSixTrace.changes(VMSixTrace.sessionTwo)
            let spots: [(Double, PixelRect)] = [(3.3, PixelRect(x: 200, y: 1100, w: 160, h: 120)), (12.7, PixelRect(x: 1500, y: 300, w: 200, h: 200)),
                                                 (30.1, PixelRect(x: 900, y: 700, w: 120, h: 160)), (55.4, PixelRect(x: 60, y: 400, w: 240, h: 180))]
            for (k, (t, px)) in spots.enumerated() {
                c.append(ReplayChange(t: t + off, rects: [px], add: [ReplayJudge.Picture(rect: px, id: 90_000 + k, flagged: true)]))
            }
            r.run(until: 60, changes: c.sorted { $0.t < $1.t })
            all += r.watches.map { ($0.coveredAt ?? .infinity) - $0.since }
        }
        let v = all.sorted()
        return (v[v.count / 2], v[v.count * 9 / 10], v.last ?? .infinity, v.filter { $0 > Register.TIME_TO_COVER }.count, v.count)
    }

    @Test(.enabled(if: Self.measuring), arguments: Rules.allCases) func measure(_ rules: Rules) {
        func s(_ x: Double?) -> String { x.map { $0.isFinite ? String(format: "%.1f s", $0) : "never" } ?? "never" }
        var lines: [String] = []
        let a = Self.launch(rules, notificationCenterLeaves: false), an = Self.launch(rules, notificationCenterLeaves: true)
        lines.append("A launch: under half \(s(a.half)), \(a.judgements) judgements over 240 s")
        lines.append("A with Notification Center leaving: under half \(s(an.half)), \(an.judgements) judgements over 240 s")
        lines.append("session 2 text and borderline: under half \(s(Self.sessionTwo(rules, borderlineEvery: 10, textRows: 8)))")
        lines.append("session 2 plain: under half \(s(Self.sessionTwo(rules, borderlineEvery: 0, textRows: 0)))")
        let dd = Self.busyD(rules)
        lines.append("D busy page: under half \(s(dd.half)) after the stop, \(dd.judgements) judgements after it")
        let e = Self.canvasE(rules)
        lines.append(String(format: "E canvas: covered %.2f while animating, clear %@ after", e.mean, s(e.clear)))
        let st = Self.strip(rules)
        lines.append(String(format: "strip of new content: first minute %.3f, later %.3f, %.2f of a core", st.first, st.later, st.cpu))
        let m = Self.minute(rules)
        lines.append(String(format: "clock minute: held %.2f s, %d judgements", m.held, m.judgements))
        let pg = Self.pageSim(rules)
        lines.append("busy page (8 rows a frame, 60 s): under half \(s(pg.half)), clear \(s(pg.clear)), \(pg.judgements) judgements")
        let np = Self.newPictures(rules)
        lines.append(String(format: "new pictures while session 2 settles: covered after %.3f s (median), %.3f (9 in 10), %.3f at most; %d of %d past TIME_TO_COVER", np.median, np.p90, np.max, np.over, np.n))
        lines.append("Dock flicker: \(Self.dockFlicker(rules))")
        lines.append("no flicker: \(Self.dockFlicker(rules, flicker: false))")
        for single in [FairRecheckTests.Single.gone, .noCall] {
            let c: (DisplayPipeline) -> Void = { Self.configure($0, rules) }
            lines.append("single behind a group (\(single)): \(FairRecheckTests.describe(FairRecheckTests.run(c, single: single)))")
            lines.append("group lifting after 60 s (\(single)): \(FairRecheckTests.describe(FairRecheckTests.run(c, single: single, competeUntil: 60, untilGroupLifts: true)))")
        }
        let fl = FairRecheckTests.run({ Self.configure($0, rules) }, single: .noCall, limit: 120, flicker: true, untilGroupLifts: true)
        lines.append("strip beside the covers: covers a change \(fl.stripCovers), \(fl.judgements) judgements in \(String(format: "%.0f", fl.seconds)) s")
        print(lines.map { "MEASURE \(rules): \($0)" }.joined(separator: "\n"))
    }
}
