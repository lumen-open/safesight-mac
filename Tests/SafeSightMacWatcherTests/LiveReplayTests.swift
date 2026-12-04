// SPDX-License-Identifier: Apache-2.0
// The sixth live run, replayed: the measurements the screen showed, and the bounds the cover layer must keep.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

enum VMSixTrace {
    /// Session 2's frames with changed pixels, launch to 362 s, from the lab log's `cap` lines (time, then the changed
    /// rectangles in frame pixels). Where a line gave several areas, they are spread over its logged box with its logged
    /// pixel count; the Dock's and the menu bar's repeating changes are the two Dock-edge blocks and the clock's.
    static let sessionTwo: String = """
    1.559 1120,64,32,96
    1.575 1728,0,32,32
    1.625 704,0,64,64 1024,32,64,64 1376,64,64,64 1696,96,64,64
    1.643 896,0,64,64 1280,64,64,64 1696,96,64,64
    1.659 1376,0,64,64 1696,0,64,64
    1.675 1376,0,64,64 1696,0,64,64
    1.692 1376,0,64,64 1696,0,64,64
    1.708 1376,0,64,64 1696,0,64,64
    1.726 1376,0,64,64 1696,0,64,64
    1.741 1056,64,64,96
    1.775 608,0,96,96 800,32,96,96 992,64,96,96 1184,96,96,96 1344,128,96,96 1536,160,96,96 1728,192,96,96 1920,224,96,96
    1.783 1248,0,800,448
    1.796 1344,0,64,64 1696,0,64,64
    1.814 1344,0,96,64 1664,0,96,64
    1.836 1344,0,64,64 1696,0,64,64
    1.853 1344,0,64,64 1696,0,64,64
    1.871 1728,0,32,64
    1.904 1344,0,96,64 1664,0,96,64
    1.906 1344,0,96,64 1664,0,96,64
    1.920 1344,0,96,64 1664,0,96,64
    1.937 1344,0,96,64 1664,0,96,64
    1.955 1344,0,96,64 1664,0,96,64
    1.989 1344,0,96,64 1664,0,96,64
    2.008 1344,0,96,64 1664,0,96,64
    2.024 1344,0,96,64 1664,0,96,64
    2.061 1344,0,96,64 1664,0,96,64
    2.078 1344,0,96,64 1664,0,96,64
    2.095 1344,0,96,64 1664,0,96,64
    2.114 1344,0,96,64 1664,0,96,64
    2.130 608,0,32,128 1184,0,32,128 1728,0,32,128
    2.149 1728,0,32,64
    2.165 1728,0,32,64
    2.225 1728,0,32,64
    2.260 1728,0,32,64
    2.276 1728,0,32,64
    2.294 1728,32,32,32
    2.329 1344,0,160,64 1600,0,160,64
    2.345 1472,0,96,64 1664,0,96,64
    2.368 1472,0,96,64 1664,0,96,64
    2.380 1472,0,160,64
    2.408 1472,0,160,64
    2.428 1344,0,288,64
    2.442 1440,0,192,64
    2.458 1440,0,192,64
    2.476 1440,0,192,64
    2.491 1440,0,192,64
    2.508 1440,0,192,64
    2.526 1440,0,192,64
    2.543 1440,0,192,64
    2.561 1440,0,192,64
    2.577 1472,0,128,64
    2.596 1440,0,192,64
    2.613 1472,0,128,64
    2.631 1472,0,128,64
    3.818 1440,0,192,64
    58.460 1952,0,32,64
    118.445 1952,0,32,64
    160.264 352,1408,64,128 1120,1408,64,128 1920,1408,64,128
    160.287 64,1408,32,128 512,1408,32,128 992,1408,32,128 1472,1408,32,128 1920,1408,32,128
    160.892 64,1408,64,128 1920,1408,64,128
    162.673 64,1408,64,128 1920,1408,64,128
    163.001 64,1408,64,128 1920,1408,64,128
    164.020 64,1408,64,128 1920,1408,64,128
    164.267 64,1408,64,128 1920,1408,64,128
    165.283 64,1408,960,128 1024,1408,960,128
    165.335 64,1408,960,128 1024,1408,960,128
    166.351 64,1408,64,128 1920,1408,64,128
    174.719 64,1408,64,128 1920,1408,64,128
    177.767 64,1408,64,128 1920,1408,64,128
    178.456 1920,0,64,64
    178.555 64,1408,64,128 1920,1408,64,128
    180.033 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    180.162 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    185.747 64,32,96,96 960,736,96,96 1888,1440,96,96
    185.808 64,32,96,96 960,736,96,96 1888,1440,96,96
    187.076 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    187.195 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    192.511 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    192.757 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    193.744 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    195.015 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    198.909 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    198.926 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    199.925 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    200.057 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    201.142 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    201.181 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    202.382 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    202.619 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    204.459 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    204.560 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    207.109 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    207.225 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    209.892 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    209.977 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    211.060 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    212.800 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    214.644 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    215.257 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    222.958 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    223.080 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    224.465 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    224.658 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    225.775 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    230.099 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    231.209 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    231.291 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    232.392 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    232.442 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    233.526 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    238.444 1952,0,32,64
    238.495 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    239.692 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    239.791 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    241.183 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    241.374 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    242.581 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    242.675 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    243.893 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    244.209 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    246.379 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    246.608 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    247.749 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    247.830 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    252.977 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    254.110 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    255.843 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    255.909 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    257.693 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    261.532 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    262.743 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    262.781 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    263.893 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    263.976 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    265.060 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    265.158 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    266.226 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    269.145 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    273.055 1312,64,64,96
    274.087 64,1408,64,128 1920,1408,64,128
    275.374 64,1408,64,128 1920,1408,64,128
    276.890 64,1408,64,128 1920,1408,64,128
    278.023 64,1408,64,128 1920,1408,64,128
    279.035 64,1408,64,128 1920,1408,64,128
    280.135 64,1408,64,128 1920,1408,64,128
    281.151 64,1408,64,128 1920,1408,64,128
    283.456 64,1408,64,128 1920,1408,64,128
    284.501 64,1408,64,128 1920,1408,64,128
    297.463 64,1408,64,128 1920,1408,64,128
    298.458 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    298.594 64,64,96,96 960,768,96,96 1888,1440,96,96
    300.609 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    300.710 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    305.311 64,1408,64,128 1920,1408,64,128
    317.452 64,1408,64,128 1920,1408,64,128
    318.440 64,1408,64,128 1920,1408,64,128
    332.223 64,1408,64,128 1920,1408,64,128
    333.237 64,1408,64,128 1920,1408,64,128
    344.206 64,1408,64,128 1920,1408,64,128
    345.205 64,1408,64,128 1920,1408,64,128
    358.413 64,1408,64,128 1920,1408,64,128
    358.456 1952,0,32,64
    359.660 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    359.770 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    361.166 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    361.340 64,1408,64,128 1920,1408,64,128 1952,0,32,32 1952,32,32,32
    """

    static func changes(_ s: String, from: Double = 0, shift: Double = 0) -> [ReplayChange] {
        s.split(separator: "\n").compactMap { line in
            let p = line.split(separator: " ")
            guard let t = Double(p[0]), t >= from else { return nil }
            let rs = p.dropFirst().map { r -> PixelRect in
                let v = r.split(separator: ",").map { Int($0)! }
                return PixelRect(x: v[0], y: v[1], w: v[2], h: v[3])
            }
            return ReplayChange(t: t - from + shift, rects: rs)
        }
    }
}

/// The sixth live run, replayed off the screen (`LiveReplay`), with the cover layer's rules as they were for the run
/// (`rulesBeforeRunSix`) and as they are now. The bounds are the measured values with a margin; the targets they keep are
/// in docs/STEP-1-STATUS.md. Synthetic rectangles only.
@Suite struct LiveReplayTests {
    // MARK: Scenes

    /// The menu bar's clock, once a minute.
    static func clock(_ from: Double, _ to: Double) -> [ReplayChange] {
        stride(from: from, to: to, by: 60).map { ReplayChange(t: $0, rects: [PixelRect(x: 1920, y: 16, w: 96, h: 28)]) }
    }

    /// The Dock's own changes as session 2 logged them from 160 s on (its two ends, and the clock with them), repeated.
    static func dockLoop(from t0: Double, to t1: Double) -> [ReplayChange] {
        let loop = VMSixTrace.changes(VMSixTrace.sessionTwo, from: 160)
        var c: [ReplayChange] = [], base = t0
        while base < t1 { c += loop.map { var x = $0; x.t += base; return x }.filter { $0.t < t1 }; base += 202 }
        return c
    }

    /// Session 1's desktop (the Finder window, no Safari), judged until nothing is covered or waiting.
    static func settledDesktop(before: Bool = false, borderlineEvery: Int = 0) -> (LiveReplay, Double) {
        let r = LiveReplay(windows: VMSixScreen.sessionOneWindows, pictures: VMSixScreen.pictures(safari: false, borderlineEvery: borderlineEvery))
        r.p.rulesBeforeRunSix = before
        return (r, r.settle())
    }

    /// The 14-block change of session 1 (1567.5 s): two far-apart blocks, one in the Finder window and one Dock icon.
    static let fourteenBlocks = [PixelRect(x: 448, y: 192, w: 128, h: 64), PixelRect(x: 1888, y: 1440, w: 64, h: 96)]
    /// Session 1's strip in the Finder window (512 by 16 points), redrawn about once a second for 140 s.
    static let strip = PixelRect(x: 448, y: 224, w: 1024, h: 32)
    static func stripFrames(from t0: Double, states: Int?) -> [ReplayChange] {
        (0..<144).map { k in ReplayChange(t: t0 + Double(k) * 140 / 144, rects: [strip], state: states.map { UInt64(100 + k % $0) }) }
    }
    static func points(_ r: PixelRect) -> CGRect { CGRect(x: CGFloat(r.x) / 2, y: CGFloat(r.y) / 2, width: CGFloat(r.w) / 2, height: CGFloat(r.h) / 2) }

    // MARK: The replay shows what the screen showed (the rules of the sixth run)

    /// Session 2 from launch: the budget spent in full (40 judgements a second, the bucket at 0 to 1), about five looks a
    /// second, and nearly the whole display covered for minutes (0.99, then Notification Center's whole-pass cover).
    @Test func beforeTheFixesSessionTwoStaysCoveredOnABudgetSpentInFull() {
        let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 0, textRows: 0))
        r.p.rulesBeforeRunSix = true
        r.start()
        r.run(until: 95, changes: VMSixTrace.changes(VMSixTrace.sessionTwo))
        let span = r.records.filter { $0.t >= 10 && $0.t < 90 }
        let perSecond = Double(span.map(\.judgements).reduce(0, +)) / 80
        let looks = span.filter(\.look)
        let tokens = Double(looks.map(\.tokens).reduce(0, +)) / Double(looks.count)
        #expect(perSecond >= 36 && perSecond <= 42, "the budget spent in full: \(perSecond) a second (live: 40)")
        #expect(tokens <= 5, "the bucket empty: \(tokens) on average (live: 0 to 1)")
        #expect(Double(looks.count) / 80 >= 3 && Double(looks.count) / 80 <= 9, "looks a second: \(Double(looks.count) / 80) (live: 5 to 6)")
        #expect(r.records.filter { $0.t >= 2 && $0.t < 95 }.allSatisfy { $0.share >= 0.9 }, "nearly all covered until 95 s (live: 0.99, then 0.958 until 160 s)")
    }

    /// The 14-block change with the Dock busy: blurred at once over the bounding box of the two blocks (live: 0.717).
    @Test func beforeTheFixesFourteenBlocksBlurMostOfTheDisplay() {
        let (r, s) = Self.settledDesktop(before: true)
        let t0 = s + 60
        r.run(until: t0 + 10, changes: Self.dockLoop(from: s, to: t0 + 10) + [ReplayChange(t: t0, rects: Self.fourteenBlocks)])
        let peak = r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 0
        #expect(peak >= 0.5, "the bounding box blurred: \(peak) (live: 0.717)")
    }

    /// The strip with the Dock busy: covers much larger than the strip, reset by every redraw, never lift (live: up to
    /// 0.96 of the display through session 1's strip and after).
    @Test func beforeTheFixesARepeatingStripKeepsMostOfTheDisplayCovered() {
        let (r, s) = Self.settledDesktop(before: true)
        let t0 = s + 60
        r.run(until: t0 + 60, changes: (Self.dockLoop(from: s, to: t0 + 60) + Self.stripFrames(from: t0, states: nil)).sorted { $0.t < $1.t })
        let rs = r.records.filter { $0.t >= t0 + 20 && $0.t < t0 + 60 }
        let mean = rs.map(\.share).reduce(0, +) / Double(rs.count)
        #expect(mean >= 0.5, "most of the display covered: \(mean) on average")
    }

    // MARK: The targets (the rules now)

    /// A still desktop clears within 60 s of launch (stretch: 30 s). Measured: 21 s, 22 s with every tenth picture
    /// borderline (before: 49 s and 67 s).
    @Test(arguments: [0, 10]) func aStillDesktopClearsWithinHalfAMinuteOfLaunch(borderlineEvery: Int) {
        let r = LiveReplay(windows: VMSixScreen.sessionOneWindows, pictures: VMSixScreen.pictures(safari: false, borderlineEvery: borderlineEvery))
        r.start()
        r.run(until: 45, changes: Self.clock(60, 45))
        let clear = r.clearFrom(0)
        #expect(clear != nil && clear! <= 30, "clear from \(clear.map { "\($0)" } ?? "never") s")
    }

    /// Session 2, as logged, with four kinds of content the log cannot tell apart: the gentlest (no lines of text on the
    /// page, nothing borderline), lines of text, every tenth picture borderline, and both. Under half covered within the
    /// bound, and mostly clear 15 s later (measured 29, 54, 32 and 57 s; before the fixes, never within 260 s).
    @Test(arguments: [(0, 0, 40.0), (0, 8, 70.0), (10, 0, 45.0), (10, 8, 75.0)])
    func sessionTwoIsMostlyClearWithinItsBound(borderlineEvery: Int, textRows: Int, bound: Double) {
        let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: borderlineEvery, textRows: textRows))
        r.start()
        r.run(until: bound + 20, changes: VMSixTrace.changes(VMSixTrace.sessionTwo))
        let under = r.records.first { $0.share < 0.5 }?.t
        #expect(under != nil && under! <= bound, "under half at \(under.map { "\($0)" } ?? "never") s")
        #expect(r.records.filter { $0.t >= bound + 15 }.allSatisfy { $0.share < 0.2 },
                "and mostly clear after: \(r.records.filter { $0.t >= bound + 15 }.map(\.share).max() ?? 0)")
    }

    /// The replay charges each look the pipeline's own time (`lookMs`, `newPixelsMs`, measured live with the sixth run's
    /// code) against its time limit. The pipeline's own time measured here must be no more: a replay charging less than the
    /// code takes would be optimistic. The median, so a look slowed by the machine's other work (the suite runs in
    /// parallel) does not decide it. Only in an optimised build, as the app is built: an unoptimised build compares pixels
    /// ten times slower or more, which says nothing about the app.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "the app is built optimised; run with -c release"))
    func thePipelinesOwnTimeIsNoMoreThanTheReplayCharges() {
        // Session 2 as logged (mostly looks at unchanged frames), and a page scrolled at 10 frames a second (new pixels).
        let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 10, textRows: 8))
        r.start()
        r.run(until: 90, changes: VMSixTrace.changes(VMSixTrace.sessionTwo))
        let (b, s) = Self.settledDesktop()
        let page = PixelRect(x: 104, y: 260, w: 1840, h: 794)
        let t0: Double = s + 5
        let scroll: [ReplayChange] = (0..<100).map { (k: Int) -> ReplayChange in ReplayChange(t: t0 + Double(k) / 10, rects: [page]) }
        b.run(until: t0 + 15, changes: scroll)
        let completes: [Double] = r.ownMsComplete + b.ownMsComplete
        let idles: [Double] = r.ownMsIdle + b.ownMsIdle
        let complete = Self.median(completes), idle = Self.median(idles)
        #expect(completes.count >= 50, "\(completes.count) looks at new pixels measured")
        #expect(idles.count >= 50, "\(idles.count) looks at unchanged frames measured")
        #expect(complete <= r.newPixelsMs, "a look at new pixels took \(complete) ms, charged \(r.newPixelsMs)")
        #expect(idle <= r.lookMs, "a look at an unchanged frame took \(idle) ms, charged \(r.lookMs)")
    }
    static func median(_ xs: [Double]) -> Double { xs.isEmpty ? .infinity : xs.sorted()[xs.count / 2] }
    #if DEBUG
    static let unoptimised = true
    #else
    static let unoptimised = false
    #endif

    /// The 14-block change with the Dock busy: no more than a few percent covered, even blurred at once (measured 0.012;
    /// before: 0.90), and the block in the Finder window clears within 5 s (the Dock's block lies under the Dock's own
    /// redraws, which keep their own covers).
    @Test func fourteenBlocksCoverAFewPercentAndClearWithinFiveSeconds() {
        let (r, s) = Self.settledDesktop()
        let t0 = s + 60
        let blocks = [Self.points(Self.fourteenBlocks[0])]
        var lastCovered = -Double.infinity
        r.onPlan = { t, plan in
            if t >= t0, plan.items.contains(where: { it in blocks.contains { it.rect.insetBy(dx: 1, dy: 1).intersects($0) } }) { lastCovered = t }
        }
        r.run(until: t0 + 20, changes: Self.dockLoop(from: s, to: t0 + 20) + [ReplayChange(t: t0, rects: Self.fourteenBlocks)])
        let peak = r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 1
        #expect(peak <= 0.03, "covered at most: \(peak)")
        #expect(lastCovered - t0 <= 5, "the block clears \(lastCovered - t0) s after the change")
    }

    /// The strip, redrawn once a second through a few states (a spinner, a progress bar): never more covered than its
    /// own area, and its judging under 15% of a core (measured 2%).
    @Test func aRepeatingStripCoversNoMoreThanItselfAndCostsLittle() {
        let (r, s) = Self.settledDesktop()
        let t0 = s + 5
        r.run(until: t0 + 140, changes: Self.stripFrames(from: t0, states: 4))
        let own = Double(Self.strip.w * Self.strip.h) / Double(VMSixScreen.width * VMSixScreen.height)
        let most = r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 1
        let cpu = r.judgingCPU(t0 + 5, t0 + 140)
        #expect(most <= own, "covered at most \(most) against its own \(own)")
        #expect(cpu < 0.15, "judging: \(cpu) of a core")
    }

    /// A strip whose content is new at every redraw costs what judging it takes: about 35 judgements a redraw (its grown
    /// whole pass, 16, and the pictures it cuts), about 24% of a core, as before the fixes. For its first minute it covers
    /// its own 1% of the display; from about 70 s, what waits in its window past `KEPT_WHILE_JUDGED_AGAIN` to be judged
    /// again is covered as well: 8% of the display (before the fixes: 14%). Saving energy covers more, never shows sooner.
    /// With the Dock busy as well, at most 4% of the display is covered on average (before: 0.55).
    ///
    /// Started 5 s after the desktop settles, one cover's call over the picture beside the strip, 15 s in, is given 5
    /// judgements where the picture's entries cost 6 each (judging the same evidence once spent a little less earlier,
    /// and the budget comes in with time). Left unjudged, the picture stays covered, its cover joins the strip's, and the
    /// strip's calls from then on reach over both: 3.7% of the display, 0.40 of a core. With the rules before, what is
    /// covered later varies with the start time in the same way (`theStripAtEightStartTimes`). Here: at most 4% in the first
    /// minute, at most 0.45 of a core.
    @Test func aStripOfNewContentCoversItselfThenWhatWaitsPastTheLimit() {
        let (r, s) = Self.settledDesktop()
        let t0 = s + 5
        r.run(until: t0 + 140, changes: Self.stripFrames(from: t0, states: nil))
        let own = Double(Self.strip.w * Self.strip.h) / Double(VMSixScreen.width * VMSixScreen.height)
        let most = r.records.filter { $0.t >= t0 && $0.t < t0 + 60 }.map(\.earlyShare).max() ?? 1
        let later = r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 1
        let cpu = r.judgingCPU(t0 + 5, t0 + 140)
        #expect(most <= 0.04, "covered at most \(most) in the first minute against its own \(own)")
        #expect(later <= 0.09, "and at most \(later) later")
        #expect(cpu <= 0.45, "judging: \(cpu) of a core (the detector's own cost for a new strip a second)")

        let (b, s2) = Self.settledDesktop()
        let t1 = s2 + 60
        b.run(until: t1 + 60, changes: (Self.dockLoop(from: s2, to: t1 + 60) + Self.stripFrames(from: t1, states: nil)).sorted { $0.t < $1.t })
        let rs = b.records.filter { $0.t >= t1 + 20 && $0.t < t1 + 60 }
        let mean = rs.map(\.share).reduce(0, +) / Double(rs.count)
        #expect(mean <= 0.04, "with the Dock busy: \(mean) on average")
    }

    /// The strip of new content started at eight times after the desktop settles (3 to 7 s), as most outcomes depend on
    /// when its calls fall against the budget coming in. Measured (first minute, later, judging): the median start covers
    /// its own 1%, then 3.7%, at 0.26 of a core; two starts of the eight cover 2.4% and 3.7% in the first minute at 0.32
    /// and 0.40 of a core; at worst 11.5% later. Before (`rulesBeforeJudgeOnce`): 1%, then 6.3%, at 0.24; at worst 11.5%
    /// later. The median start is held to the bounds above; every start to 4%, 12% and half a core. Optimised builds only.
    @Test(.enabled(if: !Self.unoptimised, "run with -c release")) func theStripAtEightStartTimes() {
        let own = Double(Self.strip.w * Self.strip.h) / Double(VMSixScreen.width * VMSixScreen.height)
        var most: [Double] = [], later: [Double] = [], cpu: [Double] = []
        for d in [3.0, 4.0, 5.0, 5.1, 5.25, 5.5, 6.0, 7.0] {
            let (r, s) = Self.settledDesktop()
            let t0 = s + d
            r.run(until: t0 + 140, changes: Self.stripFrames(from: t0, states: nil))
            most.append(r.records.filter { $0.t >= t0 && $0.t < t0 + 60 }.map(\.earlyShare).max() ?? 1)
            later.append(r.records.filter { $0.t >= t0 }.map(\.earlyShare).max() ?? 1)
            cpu.append(r.judgingCPU(t0 + 5, t0 + 140))
        }
        // The upper median of eight: the fifth smallest.
        func median(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
        #expect(median(most) <= 1.5 * own, "first minute: \(most)")
        #expect(median(later) <= 0.09, "later: \(later)")
        #expect(median(cpu) <= 0.3, "judging: \(cpu)")
        #expect(most.allSatisfy { $0 <= 0.04 } && later.allSatisfy { $0 <= 0.12 } && cpu.allSatisfy { $0 <= 0.5 },
                "every start: \(most), \(later), \(cpu)")
    }

    /// An unchanging screen judged before: nothing covered, and nothing judged (as before the fixes).
    @Test(arguments: [false, true]) func anUnchangingJudgedScreenCostsNothingAndShowsEverything(before: Bool) {
        let (r, s) = Self.settledDesktop(before: before)
        r.run(until: s + 120)
        #expect(r.records.allSatisfy { $0.share == 0 }, "nothing covered")
        #expect(r.records.map(\.judgements).reduce(0, +) == 0, "nothing judged")
    }

    /// The Finder window's content scrolled for 10 s (new content at 10 frames a second): clear within 30 s of the
    /// scrolling stopping (measured 14.6 s at 30 frames a second; before: not clear within 60 s).
    @Test func aBusyPageClearsWithinHalfAMinuteOfScrollingStopping() {
        let (r, s) = Self.settledDesktop()
        let area = PixelRect(x: 104, y: 260, w: 1840, h: 794)
        let t0 = s + 5
        r.run(until: t0 + 40, changes: (0..<100).map { k in ReplayChange(t: t0 + Double(k) / 10, rects: [area]) })
        let clear = r.clearFrom(t0 + 10).map { $0 - t0 - 10 }
        #expect(clear != nil && clear! <= 25, "clear \(clear.map { "\($0)" } ?? "never") s after the scrolling stopped")
    }

    /// A 200 by 150 point region animating at 10 frames a second: covered at about its own area (measured 1.1 times), and
    /// nothing else covered (before: up to 0.54 of the display), for `KEPT_WHILE_JUDGED_AGAIN`. (Past it, what of its
    /// window waited that long to be judged again is covered until judged: the replay measured 0.54 of the display from
    /// about 40 s on. Judging changes far apart in calls of their own would end that wait.)
    @Test func anAnimatedRegionCoversAboutItsOwnArea() {
        let (r, s) = Self.settledDesktop()
        let area = PixelRect(x: 1200, y: 500, w: 400, h: 300), g = Self.points(area)
        let t0 = s + 5
        var outside = 0.0
        r.onPlan = { t, plan in
            guard t > t0 + 2 else { return }
            let o = plan.items.filter { !g.insetBy(dx: -16, dy: -16).contains($0.rect) }.map { $0.rect.width * $0.rect.height }.reduce(0, +)
            outside = max(outside, Double(o) / (1024 * 768))
        }
        let span = Register.KEPT_WHILE_JUDGED_AGAIN - 2
        r.run(until: t0 + span, changes: (0..<Int(span * 10)).map { k in ReplayChange(t: t0 + Double(k) / 10, rects: [area]) })
        let own = Double(g.width * g.height) / (1024 * 768)
        let most = r.records.filter { $0.t >= t0 + 2 }.map(\.share).max() ?? 1
        #expect(most <= 1.25 * own, "covered at most \(most) against its own \(own)")
        #expect(outside == 0, "covered outside it: \(outside)")
    }

    /// New flagged pictures appearing while session 2 settles, on a budget spent in full: each is covered within
    /// `TIME_TO_COVER` of its frame (measured 152 to 387 ms: a frame that comes while a long look runs waits for it; in the
    /// app the frame queue covers a frame left waiting that long, `WAITING_FRAME_COVER`, which the replay does not model).
    @Test func newPicturesAreCoveredInTimeWhileTheScreenSettles() {
        let r = LiveReplay(windows: VMSixScreen.sessionTwoWindows, pictures: VMSixScreen.pictures(safari: true, borderlineEvery: 0))
        r.start()
        var c = VMSixTrace.changes(VMSixTrace.sessionTwo)
        let spots: [(Double, PixelRect)] = [(3.3, PixelRect(x: 200, y: 1100, w: 160, h: 120)), (12.7, PixelRect(x: 1500, y: 300, w: 200, h: 200)),
                                             (30.1, PixelRect(x: 900, y: 700, w: 120, h: 160)), (55.4, PixelRect(x: 60, y: 400, w: 240, h: 180))]
        for (k, (t, px)) in spots.enumerated() {
            c.append(ReplayChange(t: t, rects: [px], add: [ReplayJudge.Picture(rect: px, id: 90_000 + k, flagged: true)]))
        }
        r.run(until: 60, changes: c.sorted { $0.t < $1.t })
        #expect(r.watches.count == spots.count)
        for w in r.watches {
            let after = w.coveredAt.map { $0 - w.since } ?? .infinity
            #expect(after <= Register.TIME_TO_COVER, "the picture at \(w.since) s covered after \(after) s")
        }
    }
}
