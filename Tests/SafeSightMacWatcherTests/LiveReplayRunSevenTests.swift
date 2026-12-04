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
    /// re-judge is due. Small pictures cost the students too (live: every call's judgements are even, 4 a small piece).
    static func minute(before: Bool) -> Minute {
        let r = LiveReplay(windows: windows, pictures: VMSixScreen.pictures(safari: true) + clockLetters)
        r.judge.studentCost = 2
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

    /// After: the cover's call is over the cover itself (`groupShrinksBelow`), and it lifts within about a second; what the minute
    /// still costs is mostly the full re-judge that was due anyway (measured: held 1.0 s and 234 judgements, against
    /// 9.2 s and 1184 before).
    @Test func aClockMinuteCostsLittleAndItsCoverLiftsWithinASecond() {
        let m = Self.minute(before: false)
        #expect(m.coveredFor <= 1.5, "held for \(m.coveredFor) s")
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
}
