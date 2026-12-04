// SPDX-License-Identifier: Apache-2.0
// Judging the same evidence once: the slice grid of a window the size of the display, and content that keeps changing
// under plain covers judged about once a second. Each test also runs the rules before (`rulesBeforeJudgeOnce`). Synthetic
// rectangles only; time is simulated.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct JudgeOnceTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    let t = JudgeTarget.window(number: 10, ownerPID: 500)
    let settle = StillScreenSettlesTests()

    /// A settled screen (one window over the display, a grid of pictures, all judged), then `covers` held, looked at with
    /// nothing changed from `t = 2`, a look every quarter second.
    func pipeline(before: Bool) -> (DisplayPipeline, CostJudge, WindowSnapshot) {
        let judge = CostJudge(entries: StillScreenSettlesTests.grid(PixelRect(x: 0, y: 0, w: 600, h: 400), step: 40), blindCalls: 0)
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let plans = settle.still(p, Fixtures.blank(600, 400), snap, seconds: 1)
        #expect(StillScreenSettlesTests.settledAt(plans) != nil && p.held.isEmpty, "settled first")
        p.rulesBeforeJudgeOnce = before
        judge.log = []
        return (p, judge, snap)
    }
    func look(_ p: DisplayPipeline, _ judge: CostJudge, _ snap: WindowSnapshot, at time: Double, _ k: Int) {
        judge.look = k
        _ = p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: time), snapshot: snap, now: time)
    }
    func near(_ a: PixelRect, _ b: CGRect) -> Bool { settle.near(a, b) }

    /// The slice grid of a window the size of the display (Notification Center's and the Dock's on macOS 26) stays on the
    /// display's grid when content in it scrolls; a smaller window's grid moves with its content, as before.
    @Test(arguments: [false, true]) func aDisplaySizedWindowKeepsTheDisplaysSliceGrid(before: Bool) {
        let p = DisplayPipeline(display: d, judger: CostJudge(entries: [], blindCalls: 0), budgetShare: 1e6, ignoredPIDs: [])
        p.rulesBeforeJudgeOnce = before
        let map = CaptureMap(displayBounds: d.bounds, contentRect: CGRect(origin: .zero, size: d.bounds.size), contentScale: 1,
                             scaleFactor: 2, pixelWidth: 1200, pixelHeight: 800)!
        let small = JudgeTarget.window(number: 11, ownerPID: 501)
        let snap = WindowSnapshot(windows: [WindowInfo(number: 10, ownerPID: 500, layer: 20, bounds: d.bounds),
                                            WindowInfo(number: 11, ownerPID: 501, layer: 0, bounds: CGRect(x: 50, y: 40, width: 300, height: 200))], time: 0)
        p.contentOffset[t] = Translation(dx: 0, dy: 37); p.contentOffset[small] = Translation(dx: 0, dy: 37)
        #expect(p.sliceAnchor(t, snap, map) == (before ? SliceAnchor(x: 0, y: 37) : SliceAnchor(x: 0, y: 0)))
        #expect(p.sliceAnchor(small, snap, map) == SliceAnchor(x: 100, y: 117))
    }

    /// Content that keeps changing wholly under a plain cover (a canvas animating under the cover of its page loading) is
    /// judged about once a second, not at every frame; a change that reaches past the cover is judged at once; and once the
    /// content holds still it is judged at the next look. The cover never lifts while its content changes. (Before: judged
    /// at every frame.)
    @Test(arguments: [false, true]) func contentChangingUnderAPlainCoverIsJudgedAboutOnceASecond(before: Bool) {
        let (p, judge, snap) = pipeline(before: before)
        let cover = CGRect(x: 100, y: 100, width: 300, height: 200), inside = PixelRect(x: 140, y: 140, w: 200, h: 120)
        p.held = [DisplayPipeline.Held(target: t, rel: cover, whole: false, kind: .plain, clean: 0, fromOverload: true)]
        var img = Fixtures.blank(600, 400)
        var calls: [(t: Double, over: Bool)] = []
        var lifted = false, watching = true
        let fps = 30.0
        var k = 0
        func frame(_ time: Double, _ rs: [PixelRect]) {
            k += 1; judge.look = k
            let n0 = judge.log.count
            for r in rs { Fixtures.paint(&img, r, channel: nil, seed: UInt32(k)); judge.changed(r) }
            let f = rs.isEmpty ? CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: time)
                : Fixtures.frame(img, display: d, scale: 1, dirty: rs, t: time)
            let plan = p.process(f, snapshot: snap, now: time)
            for c in judge.log[n0...] { calls.append((time, c.area.intersects(inside))) }
            if watching && !plan.covers(CGRect(x: 140, y: 140, width: 200, height: 120)) { lifted = true }
        }
        // Six seconds of changes inside the cover; half a second still (the cover still held), then one more change inside;
        // two more seconds of changes, then three frames that also change something past the cover; then still.
        var time = 2.0
        while time < 8 { frame(time, [inside]); time += 1 / fps }
        let firstStill = time + 0.25
        for _ in 0..<2 { time += 0.25; frame(time, []) }
        time += 0.25
        let again = time
        while time < again + 2 { frame(time, [inside]); time += 1 / fps }
        var past: [Double] = []
        for _ in 0..<3 { past.append(time); frame(time, [inside, PixelRect(x: 300, y: 250, w: 200, h: 100)]); time += 1 / fps }
        watching = false
        for _ in 0..<4 { time += 0.25; frame(time, []) }
        // Looks that judged it, from 4 s to 8 s.
        let changing = Set(calls.filter { $0.t >= 4 && $0.t < 8 && $0.over }.map(\.t)).count
        if before {
            #expect(changing >= 60, "before: judged at every frame (\(changing) looks in 4 s)")
        } else {
            #expect(changing >= 3 && changing <= 5, "judged about once a second while it keeps changing (\(changing) looks in 4 s)")
        }
        #expect(past.allSatisfy { f in calls.contains { $0.t == f } }, "a change reaching past the cover is judged in its own look")
        #expect(calls.contains { $0.t == again && $0.over }, "a change after the content held still is judged in its own look")
        #expect(calls.contains { $0.t == firstStill && $0.over }, "judged at the first look once it holds still")
        #expect(!lifted, "the cover never lifts while its content changes, nor in the half second still")
    }

    /// Frames of content changing under `covers` for `seconds` from `t = 2`, 30 a second: the looks (by time) whose calls
    /// reached `inside`, and when `watch` was first in sight.
    func changing(_ p: DisplayPipeline, _ judge: CostJudge, _ snap: WindowSnapshot, inside: PixelRect, seconds: Double,
                  watch: CGRect, watchFrom: Double = 0, at: ((Double) -> Void)? = nil) -> (looks: Set<Double>, shownAt: Double?) {
        var img = Fixtures.blank(600, 400)
        var looks: Set<Double> = []
        var time = 2.0, k = 0
        var shownAt: Double?
        while time < 2 + seconds {
            k += 1; judge.look = k
            at?(time)
            let n0 = judge.log.count
            Fixtures.paint(&img, inside, channel: nil, seed: UInt32(k)); judge.changed(inside)
            let plan = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [inside], t: time), snapshot: snap, now: time)
            if shownAt == nil && time >= watchFrom && !plan.covers(watch) { shownAt = time }
            if judge.log[n0...].contains(where: { $0.area.intersects(inside) }) { looks.insert(time) }
            time += 1.0 / 30
        }
        return (looks, shownAt)
    }

    /// Under a blur (the picture partly seen), content that keeps changing is judged at every frame, as before.
    @Test func contentChangingUnderABlurIsJudgedAtEveryFrame() {
        let (p, judge, snap) = pipeline(before: false)
        let cover = CGRect(x: 100, y: 100, width: 300, height: 200), inside = PixelRect(x: 140, y: 140, w: 200, h: 120)
        let tile = ContainBlur.make(Fixtures.blank(600, 400), PixelRect(x: 100, y: 100, w: 300, h: 200))!
        p.held = [DisplayPipeline.Held(target: t, rel: cover, whole: false, kind: .blur(tile), clean: 0, fromOverload: true)]
        let r = changing(p, judge, snap, inside: inside, seconds: 4, watch: CGRect(x: 140, y: 140, width: 200, height: 120))
        #expect(r.looks.count >= 100, "judged at every frame: \(r.looks.count) looks in 4 s")
    }

    /// Another cover of the same window over content that holds still (held from 4 s, once the changes beside it are
    /// judged about once a second) is judged at every look as before, and lifts after its four clean rounds.
    @Test func aStillCoverBesideChangingContentStillLifts() {
        let (p, judge, snap) = pipeline(before: false)
        let moving = CGRect(x: 100, y: 100, width: 300, height: 200), still = CGRect(x: 440, y: 260, width: 120, height: 100)
        p.held = [DisplayPipeline.Held(target: t, rel: moving, whole: false, kind: .plain, clean: 0, fromOverload: true)]
        var added = false
        let r = changing(p, judge, snap, inside: PixelRect(x: 140, y: 140, w: 200, h: 120), seconds: 6, watch: still, watchFrom: 4) { time in
            if time >= 4 && !added { added = true; p.held.append(DisplayPipeline.Held(target: self.t, rel: still, whole: false, kind: .plain, clean: 0, fromOverload: true)) }
        }
        // After its first second of changes (judged at every frame), about once a second.
        let late = r.looks.filter { $0 >= 3.5 }.count
        #expect(late >= 3 && late <= 6, "the changing content judged about once a second: \(late) looks in 4.5 s")
        // Four clean rounds, a look each, as when nothing beside it changes.
        #expect((r.shownAt ?? .infinity) <= 4.5, "the still cover lifted at \(r.shownAt.map { "\($0)" } ?? "never")")
        #expect(p.held.contains { $0.rel == moving }, "the cover over changing content stays")
    }
}
