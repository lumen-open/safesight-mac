// SPDX-License-Identifier: Apache-2.0
// The virtual Mac's seventh live run (4 December 2026), replayed off the screen with `LiveReplay`.
//
// Run 7 had Safari open behind Finder from launch (`run7/logs/winlist-start.txt`), the menu bar's status items as windows
// of their own, and Notification Center's and the Dock's windows the size of the display in front of every app. The clock
// changes once a minute; at a minute change that falls when a full re-judge is due (`FULL_REJUDGE_SHOW_FIRST`), the live
// log shows a 16x2-point cover at the menu bar's lower edge judged about four times a second for about 10 s, 30 to 38
// judgements each time (`150.489` to `160.929`). Synthetic rectangles and noise only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct LiveReplayRunSevenTests {
    /// Run 7's window list at launch: Control Center's three status-item windows, the menu bar, Notification Center's and
    /// the Dock's display-sized windows, Safari, and Finder.
    static var windows: [WindowInfo] {
        [WindowInfo(number: 11, ownerPID: 424, layer: 25, bounds: CGRect(x: 812, y: 0, width: 32, height: 30)),
         WindowInfo(number: 12, ownerPID: 424, layer: 25, bounds: CGRect(x: 844, y: 0, width: 42, height: 30)),
         WindowInfo(number: 13, ownerPID: 424, layer: 25, bounds: CGRect(x: 886, y: 0, width: 138, height: 30)),
         WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 3, ownerPID: 472, layer: 21, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 4, ownerPID: 423, layer: 20, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 5, ownerPID: 18206, layer: 0, bounds: CGRect(x: 0, y: 30, width: 1024, height: 678)),
         WindowInfo(number: 6, ownerPID: 427, layer: 0, bounds: CGRect(x: 52, y: 91, width: 920, height: 436))]
    }

    /// The clock's letters, as the finder proposes them: twelve small pictures, all borderline (never clearly clean).
    static var clockLetters: [ReplayJudge.Picture] {
        (0..<12).map { k in ReplayJudge.Picture(rect: PixelRect(x: 1900 + 12 * k, y: 18, w: 11, h: 22), id: 9000 + k, borderline: true) }
    }

    struct Minute { var judgements: Int; var coveredFor: Double; var calls: Int; var largestCall: Int }

    /// The screen settled, then one minute change of the clock (its 32x64-pixel block, as logged) 40 s later, when the full
    /// re-judge is due. A piece costs 2 judgements, small or not (the app has no small-picture models).
    static func minute(before: Bool) -> Minute {
        let r = LiveReplay(windows: windows, pictures: VMSixScreen.pictures(safari: true) + clockLetters)
        r.p.rulesBeforeRunSeven = before
        let s = r.settle(), at = s + 40
        var calls = 0, largest = 0
        r.judge.onCall = { area, _, _ in
            if r.judge.now >= at && !r.p.held.isEmpty { calls += 1; largest = max(largest, area.w * area.h) }
        }
        r.run(until: at + 30, changes: [ReplayChange(t: at, rects: [PixelRect(x: 1952, y: 0, w: 32, h: 64)])])
        let lastHeld = r.records.last { $0.held > 0 }?.t ?? at
        return Minute(judgements: r.judge.judgements, coveredFor: lastHeld - at, calls: calls, largestCall: largest)
    }

    /// Before: the cover left at the menu bar's edge is judged again by calls over Notification Center's whole window,
    /// each paying for the window's borderline pictures, for about 10 s (live: 150.5 to 160.9 s, 30 to 38 judgements a call).
    @Test func beforeTheFixAClockMinuteKeepsATinyCoverJudgedForSeconds() {
        let m = Self.minute(before: true)
        #expect(m.coveredFor >= 5, "held for \(m.coveredFor) s")
        #expect(m.judgements >= 600, "\(m.judgements) judgements")
        #expect(m.largestCall >= 1_000_000, "the cover's calls were over \(m.largestCall) pixels")
    }

    /// After: the cover's call is over the cover itself (`groupShrinksBelow`), and it lifts within about two seconds; what the
    /// minute still costs is mostly the full re-judge that was due anyway (measured: held 1.84 s and 112 judgements, against
    /// 13.2 s and 1556 before). The bound was 1.5 s, measured 1.0 s, when the replay's judge reported a call's entries in
    /// its order of work rather than the call's order and charged 4 judgements for a small piece; with both put right
    /// (the app reports them in the call's order, and has no small-picture models) it measures 1.84 s with this change's
    /// rules and with the rules before it alike.
    @Test func aClockMinuteCostsLittleAndItsCoverLiftsWithinTwoSeconds() {
        let m = Self.minute(before: false)
        #expect(m.coveredFor <= 2.5, "held for \(m.coveredFor) s")
        #expect(m.judgements <= 400, "\(m.judgements) judgements")
    }

    /// Run 7's launch had Safari open (session 2's screen, with run 7's status-item windows), not session 1's desktop: the
    /// replay of the right screen is under half covered from 70.7 s with every tenth picture borderline (54 s with none,
    /// 82 s with every third; live: 70 to 76 s), where the replay of session 1's desktop said 21 s.
    @Test func aStillScreenWithSafariFromLaunchTakesAboutAMinuteAsLive() {
        let r = LiveReplay(windows: Self.windows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10))
        r.start()
        r.run(until: 120, changes: VMSixTrace.changes(VMSixTrace.sessionTwo))
        let half = r.records.first { $0.share < 0.5 }?.t ?? .infinity
        #expect(half >= 40 && half <= 100, "under half covered from \(half) s")
    }

    /// Run 7's window list at its end: Notification Center's window had gone (`run7/logs/winlist-end.txt`).
    static var windowsAtTheEnd: [WindowInfo] { windows.filter { $0.number != 3 } }

    /// Run 7's launch, with Notification Center's window leaving the list at 12.4 s as it did live (from then on the live log
    /// shows 72 to 82 covers judged on their own each look, nearly all given 0 or 1 judgement). Returns when the display was
    /// first under half covered.
    static func launch(before: Bool, shares: Bool = false, notificationCenterLeaves: Bool) -> Double {
        let r = LiveReplay(windows: windows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10))
        r.rulesBeforeJudgeOnce = before
        r.sharesIdenticalEntries = shares
        var changes = VMSixTrace.changes(VMSixTrace.sessionTwo)
        if notificationCenterLeaves { changes.append(ReplayChange(t: 12.4, rects: [], windows: windowsAtTheEnd)); changes.sort { $0.t < $1.t } }
        r.start()
        r.run(until: 120, changes: changes)
        return r.records.first { $0.share < 0.5 }?.t ?? .infinity
    }

    /// Run 7's launch is no slower with these rules (measured 80.0 s, and 75.3 s with Notification Center's window leaving,
    /// before and after; live: 70 to 76 s). With the founder's switch on (`Detector.sharesIdenticalEntries`: a cover's call
    /// over exactly a picture judges it once), it clears sooner: 51.9 s and 66.8 s.
    @Test(arguments: [false, true]) func theLaunchIsNoSlowerAndClearsSoonerWithSharingOn(notificationCenterLeaves: Bool) {
        let before = Self.launch(before: true, notificationCenterLeaves: notificationCenterLeaves)
        let after = Self.launch(before: false, notificationCenterLeaves: notificationCenterLeaves)
        let shared = Self.launch(before: false, shares: true, notificationCenterLeaves: notificationCenterLeaves)
        #expect(before >= 65, "before: under half from \(before) s")
        #expect(after <= before + 1, "after: under half from \(after) s, before \(before) s")
        #expect(shared <= before - 5 && shared <= (notificationCenterLeaves ? 72 : 60), "sharing on: under half from \(shared) s")
    }

    /// Run 7's busy page (scenario D): a page of thumbnails and text in Safari scrolls up and down, 6 pixels a frame at 30
    /// frames a second, for 120 s, then holds still. With the virtual Mac's cost per judgement (13.6 ms, its lab log) and a
    /// finder cost that lets a look make one window call while it scrolls, as live (0.4 ms per 10,000 pixels, a guess), the
    /// display is held about 0.96 covered while it scrolls and under half covered 84 s after it stops (live: 100 %, and
    /// 96 s). This change does not shorten it in the replay (84.2 s before and after): the covers it leaves are judged again
    /// by the call that made them, and lifting them waits for four rounds of that call's entries at about 70 judgements a
    /// second. Optimised builds only (it takes minutes unoptimised).
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with -c release"), arguments: [false, true])
    func aBusyPageThatStopsScrollingClearsNoLaterThanBefore(before: Bool) {
        let area = PixelRect(x: 32, y: 180, w: 1920, h: 1220)
        let page = ReplayPage.thumbnails(area: area, height: 8000, borderlineEvery: 10)
        let r = LiveReplay(windows: Self.windowsAtTheEnd, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10).filter { !$0.rect.intersects(area) })
        r.rulesBeforeJudgeOnce = before
        r.judge.msPerJudgement = 13.6; r.judge.finderMsPer10kPixels = 0.4
        r.sampledLookScale = 2.7
        r.page = page; r.showPage(page, offset: 0)
        let s = r.settle(), t0 = s + 20, stop = t0 + 120
        r.run(until: stop + 120, changes: page.scrolling(from: t0, to: stop))
        let during = r.records.filter { $0.t >= t0 + 5 && $0.t < stop }
        let half = r.records.first { $0.t >= stop && $0.share < 0.5 }.map { $0.t - stop } ?? .infinity
        #expect(during.map(\.share).reduce(0, +) / Double(max(1, during.count)) >= 0.9, "covered while it scrolls")
        #expect(half >= 60 && half <= 100, "under half covered \(half) s after it stopped")
    }

    /// Run 7's animated page (scenario E): Safari's page loads, then a 900x506-point canvas on it draws a new frame 30 times a
    /// second for 30 s. Replayed, the canvas is not wholly under plain covers: the parts of it judged clean in a frame are
    /// in sight until the next, and the rest is under slice-sized covers and blurs. So every frame is judged, before and
    /// after (content changing wholly under plain covers is judged about once a second, `changingUnderCover`, and that
    /// never happens here). Measured: 0.75 covered on average, the same before and after.
    /// Optimised builds only.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with -c release"), arguments: [false, true])
    func anAnimatedCanvasCostsNoMoreAndCoversAsBefore(before: Bool) {
        let safari = PixelRect(x: 0, y: 180, w: 2048, h: 1236), canvas = PixelRect(x: 120, y: 260, w: 1800, h: 1012)
        let r = LiveReplay(windows: Self.windowsAtTheEnd, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10).filter { !$0.rect.intersects(safari) })
        r.rulesBeforeJudgeOnce = before
        r.judge.msPerJudgement = 13.6
        r.sampledLookScale = 2.7
        r.canvas = ReplayCanvas(area: canvas)
        let s = r.settle(), t0 = s + 5, stop = t0 + 31
        var changes = [ReplayChange(t: t0, rects: [safari])]
        var t = t0 + 1
        while t < stop { changes.append(ReplayChange(t: t, rects: [canvas], canvasFrame: true)); t += 1.0 / 30 }
        var work: [(Double, Double)] = []
        r.onPlan = { tt, _ in work.append((tt, r.judge.workMs)) }
        r.run(until: stop + 30, changes: changes)
        let a = t0 + 5
        let w = work.filter { $0.0 >= a && $0.0 < stop }
        let core = ((w.last?.1 ?? 0) - (w.first?.1 ?? 0)) / ((stop - a) * 1000)
        let during = r.records.filter { $0.t >= a && $0.t < stop }
        let mean = during.map(\.share).reduce(0, +) / Double(max(1, during.count))
        #expect(mean >= 0.7, "covered \(mean) on average while it animates")
        #expect(core <= 1.0, "judging \(core) of a core")
        #expect(r.clearFrom(stop).map { $0 - stop <= 15 } ?? false, "clear within 15 s of the animation stopping")
    }
}
