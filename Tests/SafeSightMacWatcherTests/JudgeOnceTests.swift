// SPDX-License-Identifier: Apache-2.0
// Judging the same evidence once: the slice grid of a window the size of the display follows its scrolled content, and
// content that keeps changing under plain covers is judged about once a second. Each test also runs the rules before (`rulesBeforeJudgeOnce`). Synthetic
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

    /// The slice grid of a window the size of the display (Notification Center's and the Dock's on macOS 26, where a page
    /// scrolling in Safari scrolls) moves with its scrolled content, as a smaller window's does: so a scrolled page keeps
    /// its slices' keys and clean checks. (Anchored to the display, the eighth live run stayed covered after a long scroll.)
    @Test(arguments: [false, true]) func aDisplaySizedWindowsSliceGridFollowsItsScrolledContent(before: Bool) {
        let p = DisplayPipeline(display: d, judger: CostJudge(entries: [], blindCalls: 0), budgetShare: 1e6, ignoredPIDs: [])
        p.rulesBeforeJudgeOnce = before
        let map = CaptureMap(displayBounds: d.bounds, contentRect: CGRect(origin: .zero, size: d.bounds.size), contentScale: 1,
                             scaleFactor: 2, pixelWidth: 1200, pixelHeight: 800)!
        let small = JudgeTarget.window(number: 11, ownerPID: 501)
        let snap = WindowSnapshot(windows: [WindowInfo(number: 10, ownerPID: 500, layer: 20, bounds: d.bounds),
                                            WindowInfo(number: 11, ownerPID: 501, layer: 0, bounds: CGRect(x: 50, y: 40, width: 300, height: 200))], time: 0)
        p.contentOffset[t] = Translation(dx: 0, dy: 37); p.contentOffset[small] = Translation(dx: 0, dy: 37)
        #expect(p.sliceAnchor(t, snap, map) == SliceAnchor(x: 0, y: 37))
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

    // MARK: What is never left out of a look

    /// Content changing under a plain cover from `t = 2`, 30 frames a second, for 3 s; from 3.5 s to 4 s `during` applies
    /// to each frame (before it is processed; it may draw the frame itself). Returns the frames of 3.0 to 3.5 s and of
    /// 3.5 to 4 s, of each how many were judged (a call reaching `inside`), and how many of 3.5 to 4 s left a part out.
    func excluded(_ p: DisplayPipeline, _ judge: CostJudge, snap: @escaping (Double) -> WindowSnapshot, inside: PixelRect,
                  during: (Double, inout RGBAImage, inout [PixelRect]) -> Void) -> (sampledBefore: (Int, Int), during: (Int, Int), leftOut: Int, leftOutBefore: Int) {
        var img = Fixtures.blank(600, 400)
        var time = 2.0, k = 0
        var before = (0, 0), within = (0, 0), leftOut = 0, leftOutBefore = 0
        while time < 5 {
            k += 1; judge.look = k
            var dirty = [inside]
            Fixtures.paint(&img, inside, channel: nil, seed: UInt32(k))
            let on = time >= 3.5 && time < 4
            if on { during(time, &img, &dirty) }
            for r in dirty { judge.changed(r) }
            let n0 = judge.log.count
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: dirty, t: time), snapshot: snap(time), now: time)
            let hit = judge.log[n0...].contains { c in c.area.intersects(inside) }
            if time >= 3 && time < 3.5 { before.0 += 1; if hit { before.1 += 1 }; if p.lastTimings.sampledOut > 0 { leftOutBefore += 1 } }
            if on { within.0 += 1; if hit { within.1 += 1 }; if p.lastTimings.sampledOut > 0 { leftOut += 1 } }
            time += 1.0 / 30
        }
        return (before, within, leftOut, leftOutBefore)
    }
    let cover = CGRect(x: 100, y: 100, width: 300, height: 200), inside = PixelRect(x: 140, y: 140, w: 200, h: 120)
    func plainCover(_ p: DisplayPipeline, target: JudgeTarget? = nil) {
        p.held = [DisplayPipeline.Held(target: target ?? t, rel: cover, whole: false, kind: .plain, clean: 0, fromOverload: true)]
    }

    /// A window that turns hot is judged at every frame, even while its changes lie wholly under a plain cover.
    @Test func aHotWindowIsJudgedAtEveryFrame() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        let r = excluded(p, judge, snap: { _ in snap }, inside: inside) { _, _, _ in p.hot.insert(self.t) }
        #expect(r.sampledBefore.1 <= 2, "left out before it turned hot: \(r.sampledBefore)")
        #expect(r.during.1 == r.during.0 && r.leftOut == 0, "judged at every frame while hot: \(r.during), \(r.leftOut) left out")
    }

    /// A window that moves is judged at every frame, even when all of it is under a plain cover of its own and all of it
    /// changes.
    @Test func aMovingWindowIsJudgedAtEveryFrame() {
        let (p, judge, _) = pipeline(before: false)
        let win = PixelRect(x: 100, y: 100, w: 300, h: 200)
        p.held = [DisplayPipeline.Held(target: t, rel: CGRect(x: 0, y: 0, width: 300, height: 200), whole: false, kind: .plain, clean: 0, fromOverload: true)]
        func at(_ time: Double) -> CGFloat { time >= 3.5 && time < 4 ? CGFloat(((time - 3.5) * 30).rounded()) + 1 : 0 }
        let r = excluded(p, judge, snap: { time in Fixtures.oneWindow(CGRect(x: 100 + at(time), y: 100, width: 300, height: 200)) },
                         inside: win) { time, _, dirty in
            dirty = [PixelRect(x: 100, y: 100, w: 300 + Int(at(time)) + 1, h: 200)]
        }
        #expect(r.leftOutBefore >= 10, "left out before it moved: \(r.leftOutBefore) of \(r.sampledBefore.0)")
        #expect(r.leftOut == 0, "never left out while it moves: \(r.leftOut) of \(r.during.0) frames")
    }

    /// A password prompt is judged at every frame, even with all of it under a plain cover of its own and all of it
    /// changing.
    @Test func aPasswordPromptIsJudgedAtEveryFrame() {
        let (p, judge, _) = pipeline(before: false)
        let promptBounds = CGRect(x: 100, y: 100, width: 300, height: 200)
        let prompt = JudgeTarget.window(number: 20, ownerPID: 900)
        let withPrompt = WindowSnapshot(windows: [WindowInfo(number: 20, ownerPID: 900, layer: PasswordPrompt.level, bounds: promptBounds, passwordPrompt: true),
                                                  WindowInfo(number: 10, ownerPID: 500, layer: 0, bounds: d.bounds)], time: 0)
        plainCover(p, target: prompt)
        p.held[0].rel = CGRect(origin: .zero, size: promptBounds.size)
        let r = excluded(p, judge, snap: { _ in withPrompt }, inside: PixelRect(x: 100, y: 100, w: 300, h: 200)) { _, _, _ in }
        #expect(r.during.1 == r.during.0 && r.sampledBefore.1 == r.sampledBefore.0 && r.leftOut == 0,
                "judged at every frame, never left out: \(r.sampledBefore), \(r.during), \(r.leftOut)")
    }

    /// Content that scrolls under a plain cover is judged at every frame (its covers follow it), and it is found to have
    /// scrolled.
    @Test func scrollingContentUnderAPlainCoverIsJudgedAtEveryFrame() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        var page = Fixtures.blank(200, 600)
        Fixtures.paint(&page, PixelRect(x: 0, y: 0, w: 200, h: 600), channel: nil, seed: 3)
        var offset = 0
        let r = excluded(p, judge, snap: { _ in snap }, inside: inside) { _, img, _ in
            offset += 4
            for y in 0..<inside.h { for x in 0..<inside.w {
                let to = ((inside.y + y) * img.width + inside.x + x) * 4, from = ((offset + y) * page.width + x) * 4
                for c in 0..<4 { img.pixels[to + c] = page.pixels[from + c] }
            } }
        }
        #expect(r.sampledBefore.1 <= 2, "left out before it scrolled: \(r.sampledBefore)")
        #expect(r.during.1 >= r.during.0 - 1 && r.leftOut <= 1, "judged at (nearly) every frame while it scrolls: \(r.during), \(r.leftOut) left out")
        #expect(p.contentOffset[t] != nil, "the scrolling was found")
    }

    /// A part that holds work left over that did not change in this frame (here: a rectangle under the cover, left over)
    /// is judged as usual, not left out.
    @Test func aPartHoldingWorkThatDidNotChangeNowIsJudged() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        let left = CGRect(x: 110, y: 110, width: 20, height: 20)
        let r = excluded(p, judge, snap: { _ in snap }, inside: inside) { _, _, _ in p.pending.append(left) }
        #expect(r.sampledBefore.1 <= 2, "left out before: \(r.sampledBefore)")
        #expect(r.during.1 == r.during.0 && r.leftOut == 0, "judged at every frame with work left over in it: \(r.during), \(r.leftOut) left out")
    }

    /// A frame left out of its look keeps what changed as work left over (`pending`), so it is judged at a later look.
    @Test func whatALeftOutFrameChangedIsKeptForLater() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        var img = Fixtures.blank(600, 400)
        var leftOut = 0, kept = 0
        var time = 2.0, k = 0
        while time < 4 {
            k += 1; judge.look = k
            Fixtures.paint(&img, inside, channel: nil, seed: UInt32(k)); judge.changed(inside)
            let n0 = judge.log.count
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [inside], t: time), snapshot: snap, now: time)
            if !judge.log[n0...].contains(where: { $0.area.intersects(inside) }) {
                leftOut += 1
                if p.pending.contains(where: { $0.insetBy(dx: -0.01, dy: -0.01).contains(CGRect(x: 140, y: 140, width: 200, height: 120)) }) { kept += 1 }
            }
            time += 1.0 / 30
        }
        #expect(leftOut >= 20, "frames left out: \(leftOut)")
        #expect(kept == leftOut, "each kept as work left over: \(kept) of \(leftOut)")
    }

    /// The check that a change lies wholly under a window's plain covers looks only at the covers that reach it, and stops
    /// at the first piece none reaches: with 480 covers on the display, a change beside them, partly under them, and
    /// wholly under a tiling of them each takes a bounded number of rectangle operations.
    @Test func theUnderCoversCheckIsBoundedWithHundredsOfCovers() {
        let p = DisplayPipeline(display: d, judger: CostJudge(entries: [], blindCalls: 0), budgetShare: 1e6, ignoredPIDs: [])
        var covers: [CGRect] = []
        for i in 0..<24 { for j in 0..<20 { covers.append(CGRect(x: CGFloat(i) * 25, y: CGFloat(j) * 20, width: 25, height: 20)) } }
        func ops(_ c: CGRect, _ rs: [CGRect]) -> (Bool, Int) { let o = p.whollyOps; let v = p.wholly(c, under: rs); return (v, p.whollyOps - o) }
        let gappy = covers.enumerated().filter { $0.offset % 7 != 3 }.map(\.element)
        let tiled = ops(CGRect(x: 0, y: 0, width: 600, height: 400), covers)
        let partly = ops(CGRect(x: 0, y: 0, width: 600, height: 400), gappy)
        let small = ops(CGRect(x: 30, y: 30, width: 10, height: 10), covers)
        #expect(tiled.0 && !partly.0 && small.0)
        #expect(tiled.1 <= 480 + 4 * 480, "wholly under a tiling of 480: \(tiled.1) operations")
        #expect(partly.1 <= 2 * 480, "partly under them: stops at the first piece none reaches, \(partly.1) operations")
        #expect(small.1 <= 480 + 4, "under one of them: \(small.1) operations")
    }

    /// A look with hundreds of covers held and content changing under them takes the pipeline itself (everything but the
    /// models) a few milliseconds, as the app is built: measured about 10 ms at the 90th percentile, 4 ms with the rules
    /// before (a look that leaves the window out judges its covers on their own: about 210 calls, most judging nothing new,
    /// where the window's call counted them). Optimised builds only.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with -c release")) func aLookWithHundredsOfCoversStaysQuick() {
        let (p, judge, snap) = pipeline(before: false)
        p.clock = PipelineTimings.now  // the real clock: this one measures time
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
            // Twenty changes a frame, each under a few overlapping covers, spread over the screen.
            let dirty = (0..<20).map { n in PixelRect(x: ((k * 7 + n * 29) % 20) * 25 + 7, y: ((k * 3 + n * 11) % 16) * 20 + 5, w: 83, h: 67) }
            for r in dirty { Fixtures.paint(&img, r, channel: nil, seed: UInt32(k)); judge.changed(r) }
            // The covers are held afresh at every look (as after a long scroll, before any round could finish).
            p.held = covers
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: dirty, t: time), snapshot: snap, now: time)
            if time >= 3 { own.append(p.lastTimings.totalMs - p.lastTimings.judgeMs); held.append(p.held.count) }
            time += 1.0 / 30
        }
        let p90 = own.sorted()[own.count * 9 / 10]
        #expect(held.min() ?? 0 >= 400, "the covers held through each look: \(held.min() ?? 0)")
        #expect(p90 <= 25, "the pipeline's own work per look, 90th percentile: \(p90) ms")
    }

    /// A model failure's work left over stays marked so (`faultPending`: it never speeds the budget up) when a frame is left
    /// out of its look.
    @Test func workLeftByAModelFailureStaysMarkedWhenLeftOut() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        let failed = CGRect(x: 150, y: 150, width: 40, height: 40)
        var marked = 0, leftOut = 0, set = false
        _ = excluded(p, judge, snap: { _ in snap }, inside: inside) { _, _, _ in
            // The last frame, given the failure's work as left over: if it was left out, is the work still marked?
            if set && p.lastTimings.sampledOut > 0 { leftOut += 1; if p.faultPending.contains(where: { $0.intersects(failed) }) { marked += 1 } }
            p.pending.append(failed); p.faultPending.append(failed); set = true
        }
        #expect(leftOut >= 5 && marked == leftOut, "still marked after each frame left out: \(marked) of \(leftOut)")
    }

    /// A cover with no clean round yet over pixels that did not change in this frame (a piece split or copied in the last
    /// look) is judged in a look that leaves its window's changing content out; only covers whose own pixels changed rest.
    @Test func aCoverOverPixelsThatHeldStillIsJudgedInALookThatLeavesItsWindowOut() {
        let (p, judge, snap) = pipeline(before: false)
        plainCover(p)
        let piece = CGRect(x: 104, y: 104, width: 30, height: 30)
        var added = false, checked = 0, judged = 0
        var img = Fixtures.blank(600, 400)
        var time = 2.0, k = 0
        while time < 5 {
            k += 1; judge.look = k
            Fixtures.paint(&img, inside, channel: nil, seed: UInt32(k)); judge.changed(inside)
            if time >= 3.5 && !added {
                added = true
                p.held.append(DisplayPipeline.Held(target: t, rel: piece, whole: false, kind: .plain, clean: 0, fromOverload: true))
            }
            let n0 = judge.log.count
            _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [inside], t: time), snapshot: snap, now: time)
            if added && checked == 0 && p.lastTimings.sampledOut > 0 {
                checked += 1
                if judge.log[n0...].contains(where: { $0.area.intersects(PixelRect(x: 104, y: 104, w: 30, h: 30)) }) { judged += 1 }
            }
            time += 1.0 / 30
        }
        #expect(checked == 1 && judged == 1, "judged in the first look that left its window out: \(judged) of \(checked)")
    }

    /// What is known of content changing under covers is dropped when the display is covered whole or reset: it is judged
    /// at every frame again until it has kept changing under covers for a second anew.
    @Test func coveringOrResettingTheDisplayForgetsContentChangingUnderCovers() {
        let (p, _, _) = pipeline(before: false)
        p.changingUnderCover[t] = (since: 0, judgedAt: 0)
        _ = p.cover(because: .notYetJudged)
        #expect(p.changingUnderCover.isEmpty, "covered whole")
        p.changingUnderCover[t] = (since: 0, judgedAt: 0)
        p.reset()
        #expect(p.changingUnderCover.isEmpty, "reset")
    }
}
