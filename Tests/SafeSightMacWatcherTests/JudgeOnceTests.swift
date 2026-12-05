// SPDX-License-Identifier: Apache-2.0
// The slice grid of a window the size of the display follows its scrolled content, and a look with hundreds of covers
// held stays quick. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct JudgeOnceTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    let t = JudgeTarget.window(number: 10, ownerPID: 500)

    /// The slice grid of a window the size of the display (Notification Center's and the Dock's on macOS 26, where a page
    /// scrolling in Safari scrolls) moves with its scrolled content, as a smaller window's does, so a scrolled page keeps its
    /// slices' keys and clean checks. (An earlier version of this change anchored it to the display.)
    @Test func aDisplaySizedWindowsSliceGridFollowsItsScrolledContent() {
        let p = DisplayPipeline(display: d, judger: CostJudge(entries: [], blindCalls: 0), budgetShare: 1e6, ignoredPIDs: [])
        let map = CaptureMap(displayBounds: d.bounds, contentRect: CGRect(origin: .zero, size: d.bounds.size), contentScale: 1,
                             scaleFactor: 2, pixelWidth: 1200, pixelHeight: 800)!
        let small = JudgeTarget.window(number: 11, ownerPID: 501)
        let snap = WindowSnapshot(windows: [WindowInfo(number: 10, ownerPID: 500, layer: 20, bounds: d.bounds),
                                            WindowInfo(number: 11, ownerPID: 501, layer: 0, bounds: CGRect(x: 50, y: 40, width: 300, height: 200))], time: 0)
        p.contentOffset[t] = Translation(dx: 0, dy: 37); p.contentOffset[small] = Translation(dx: 0, dy: 37)
        #expect(p.sliceAnchor(t, snap, map) == SliceAnchor(x: 0, y: 37))
        #expect(p.sliceAnchor(small, snap, map) == SliceAnchor(x: 100, y: 117))
    }

    /// The pipeline's own work (everything but the models) in one run of looks: 480 overlapping plain covers held afresh at
    /// every look (as after a long scroll, before any round could finish) and twenty changes a frame under them. Returns
    /// the 90th percentile in thread CPU milliseconds, which a loaded machine moves far less than wall time.
    func ownWorkP90() -> (p90: Double, fewestHeld: Int) {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), step: 40), blindCalls: 0)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        _ = StillScreenSettlesTests().still(p, Fixtures.blank(600, 400), snap, seconds: 1)
        p.clock = { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        var covers: [DisplayPipeline.Held] = []
        for i in 0..<24 { for j in 0..<20 {
            covers.append(DisplayPipeline.Held(target: t, rel: CGRect(x: CGFloat(i) * 25 - 3, y: CGFloat(j) * 20 - 3, width: 31, height: 26),
                                               whole: false, kind: .plain, clean: 0, fromOverload: true))
        } }
        var img = Fixtures.blank(600, 400)
        var own: [Double] = [], held: [Int] = []
        var time = 2.0, k = 0
        while time < 6 {
            k += 1; judge.look = k
            let dirty = (0..<20).map { n in PixelRect(x: ((k * 7 + n * 29) % 20) * 25 + 7, y: ((k * 3 + n * 11) % 16) * 20 + 5, w: 83, h: 67) }
            for r in dirty { Fixtures.paint(&img, r, channel: nil, seed: UInt32(k)); judge.changed(r) }
            p.held = covers
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: dirty, t: time), snapshot: snap, now: time)
            if time >= 3 { own.append(p.lastTimings.totalMs - p.lastTimings.judgeMs); held.append(p.held.count) }
            time += 1.0 / 30
        }
        return (own.sorted()[own.count * 9 / 10], held.min() ?? 0)
    }

    /// A look with hundreds of covers held and content changing under them takes the pipeline itself a few milliseconds of
    /// CPU, as the app is built (measured about 5 ms at the 90th percentile). The best of three runs, so a busy machine does not decide it. Optimised builds only: run
    /// with `swift test -c release -Xswiftc -enable-testing`.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with swift test -c release -Xswiftc -enable-testing"))
    func aLookWithHundredsOfCoversStaysQuick() {
        let runs = (0..<3).map { _ in ownWorkP90() }
        let best = runs.map(\.p90).min() ?? .infinity
        #expect(runs.allSatisfy { $0.fewestHeld >= 400 }, "the covers held through each look: \(runs.map(\.fewestHeld))")
        #expect(best <= 15, "the pipeline's own work per look, 90th percentile, best of three: \(best) ms of CPU")
    }
}
