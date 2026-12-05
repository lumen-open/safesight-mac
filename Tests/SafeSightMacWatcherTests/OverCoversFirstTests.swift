// SPDX-License-Identifier: Apache-2.0
// Why `RECHECK_JUDGES_OVER_COVERS_FIRST` is off: judging the entries over a group's covers before the others changes only
// the order within a call, but in a call too short for every entry it changes which entries that call judges, and the
// hot rule (a both-family hit turns the window hot, and a small picture judged near a cut-off is then blurred, never
// counted clean) is decided per call. Real detector, fake models that read synthetic marker colours only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import RegionFinder
@testable import SafeSightMacWatcher

/// A marker model (`MarkerModel`) that, once `flip` is set, also flags any input mostly of the green marker: a picture
/// judged near a cut-off before that comes out flagged when judged again (as fresh jitter can make one).
final class FlipModel: ScoringModel {
    let id: String, family: Family, side = 32
    let base: MarkerModel
    var flip = false
    init(id: String, family: Family, channel: Int) { self.id = id; self.family = family; base = MarkerModel(id: id, family: family, channel: channel) }
    func flagScores(_ tensors: [[UInt8]]) throws -> [Float] {
        let scores = try base.flagScores(tensors)
        let n = side * side
        return zip(tensors, scores).map { t, s in
            guard flip else { return s }
            var green = 0
            for i in 0..<n where t[n + i] > 170 && t[i] < 90 && t[2 * n + i] < 90 { green += 1 }
            return Float(green) / Float(n) > 0.2 ? 0.9 : s
        }
    }
}

@Suite struct OverCoversFirstTests {
    /// The small picture under the cover (under `hotBelow`), and the larger one beside it.
    let small = PixelRect(x: 60, y: 60, w: 44, h: 44)
    let beside = PixelRect(x: 300, y: 120, w: 96, h: 96)
    let area = PixelRect(x: 0, y: 0, w: 600, h: 400)
    var cover: PixelRect { PixelRect(x: small.x - 4, y: small.y - 4, w: small.w + 8, h: small.h + 8) }

    /// Both pictures are near a cut-off (a red stripe): judged clear, never remembered as clean.
    func page() -> RGBAImage {
        var i = Fixtures.blank(area.w, area.h)
        Fixtures.paint(&i, small, channel: nil, seed: 3)
        Fixtures.paint(&i, PixelRect(x: small.x, y: small.y, w: small.w, h: small.h / 5), channel: 0, seed: 903)
        Fixtures.paint(&i, beside, channel: nil, seed: 5)
        Fixtures.paint(&i, PixelRect(x: beside.x, y: beside.y + beside.h / 2, w: beside.w, h: beside.h / 2), channel: 1, seed: 905)
        Fixtures.paint(&i, PixelRect(x: beside.x, y: beside.y, w: beside.w, h: beside.h / 5), channel: 0, seed: 907)
        return i
    }

    /// A detector that has judged the page until everything but the two pictures is remembered as clean, the picture
    /// beside judged longest ago; then the picture beside comes out flagged when judged again.
    func primed() -> (Detector, FlipModel, FlipModel, Date) {
        let a = FlipModel(id: "fa", family: .a, channel: 0), b = FlipModel(id: "fb", family: .b, channel: 2)
        let c = Cutoffs(cover: 0.3, clean: 0.05, strike: 0.8, gridMember: 0.3, gridLow: 0.3)
        let table = ThresholdTable(schema: "test", models: ["fa": Dictionary(uniqueKeysWithValues: Band.allCases.map { ($0.rawValue, c) }),
                                                            "fb": Dictionary(uniqueKeysWithValues: Band.allCases.map { ($0.rawValue, c) })])
        let d = Detector(models: ModelSet(models: [a, b], bundleVersion: "test"), table: table, config: DetectorConfig(), finder: RegionFinder())
        let img = page()
        var t = Date(timeIntervalSince1970: 1_000_000)
        for _ in 0..<4 { _ = d.judge(img, context: JudgeContext(windowID: 7, startsCovered: false, now: t), within: area); t += 1 }
        // The small picture judged once more on its own (its cover's own call), so the picture beside is the older.
        _ = d.judge(img, context: JudgeContext(windowID: 7, startsCovered: false, now: t), within: cover)
        t += 1
        a.flip = true; b.flip = true
        return (d, a, b, t)
    }

    func call(_ d: Detector, at t: Date, budget: Int, overFirst: Bool) -> (small: RegionVerdict?, beside: RegionVerdict?, hot: Bool, v: FrameVerdict) {
        var ctx = JudgeContext(windowID: 7, startsCovered: false, now: t)
        if overFirst { ctx.firstOver = [cover] }
        let v = d.judge(page(), context: ctx, within: area, budget: budget)
        let s = v.regions.first { $0.pass == .region && $0.rect == small }, b = v.regions.first { $0.pass == .region && $0.rect == beside }
        return (s, b, v.hot, v)
    }

    /// The scene is as meant: everything but the two pictures comes from the cache, the two cost 2 each, and the picture
    /// beside, judged again with budget for everything, is a both-family hit that turns the window hot.
    @Test func theSceneIsAsMeant() {
        let (d, _, _, t) = primed()
        let r = call(d, at: t, budget: 400, overFirst: false)
        #expect(r.v.judgements == 4, "only the two pictures judged: \(r.v.judgements)")
        #expect(r.hot && r.beside?.display == .cover, "\(String(describing: r.beside))")
    }

    /// Judged in the same call, the hit beside makes the window hot in that call whatever the order: the small picture under
    /// the cover is blurred under the hot rule (not counted clean, and its cover's count starts again), as on main.
    @Test func inOneCallTheOrderChangesNothing() {
        let (d1, _, _, t1) = primed(), (d2, _, _, t2) = primed()
        let main = call(d1, at: t1, budget: 400, overFirst: false), first = call(d2, at: t2, budget: 400, overFirst: true)
        #expect(main.hot && first.hot)
        #expect(main.small?.display == .contain && main.small?.reason == .hotContext, "\(String(describing: main.small))")
        #expect(first.small?.display == main.small?.display && first.small?.reason == main.small?.reason, "\(String(describing: first.small))")
    }

    /// In calls with budget for one of the two (2 judgements), the usual order judges the picture beside first (judged
    /// longest ago): the window turns hot, the small picture is left unjudged, then blurred under the hot rule at the next
    /// calls; its cover never counts a clean round. Entries over the cover first: the small picture is judged clear in
    /// every call, the picture beside is never judged again, the window never turns hot, and the cover would count a clean
    /// round in each call, four in four calls: it would lift where the usual order keeps it. Less evidence, so off.
    @Test func inShortCallsTheOrderDecidesWhetherTheWindowTurnsHot() {
        let (d1, _, _, t1) = primed(), (d2, _, _, t2) = primed()
        var mainClear = 0, firstClear = 0, mainHot = false, firstHot = false
        for k in 0..<4 {
            let at1 = t1 + Double(k), at2 = t2 + Double(k)
            let m = call(d1, at: at1, budget: 2, overFirst: false), f = call(d2, at: at2, budget: 2, overFirst: true)
            if m.small?.display == .clear && ![.overload, .judgedEarlier, .rejudgeDue].contains(m.small!.reason) { mainClear += 1 }
            if f.small?.display == .clear && ![.overload, .judgedEarlier, .rejudgeDue].contains(f.small!.reason) { firstClear += 1 }
            mainHot = mainHot || m.hot; firstHot = firstHot || f.hot
            #expect(f.beside?.reason == .judgedEarlier, "call \(k): the picture beside is not judged again: \(String(describing: f.beside))")
        }
        #expect(mainHot && mainClear == 0, "usual order: hot \(mainHot), small picture judged clear \(mainClear) times")
        #expect(!firstHot && firstClear == 4, "entries over the cover first: hot \(firstHot), small picture judged clear \(firstClear) times")
    }
}
