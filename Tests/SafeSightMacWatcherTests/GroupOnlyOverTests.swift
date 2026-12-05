// SPDX-License-Identifier: Apache-2.0
// A group call of step 3b judges only the entries over a cover of its window, and its whole pass
// (`GROUP_CALLS_JUDGE_ONLY_OVER_COVERS`). Each cover's round rests on the same entries as before: every entry over it,
// the whole pass among them. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct GroupOnlyOverTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))
    static let page = JudgeTarget.window(number: 40, ownerPID: 860)
    var windows: [WindowInfo] {
        [WindowInfo(number: 31, ownerPID: 170, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 40, ownerPID: 860, layer: 0, bounds: CGRect(x: 0, y: 30, width: 1024, height: 738)),
         WindowInfo(number: 60, ownerPID: 415, layer: -2147483625, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))]
    }
    /// A page of pictures, every third borderline (never remembered, so judged at every call over it).
    func pictures() -> [RuleJudge.Picture] {
        var out: [RuleJudge.Picture] = []
        for row in 0..<5 { for c in 0..<6 {
            let r = PixelRect(x: 20 + 165 * c, y: 60 + 135 * row, w: 140, h: 100)
            out.append(.init(rect: r, cost: 2 * Detector.pieces(r).count, borderline: (row * 6 + c) % 3 == 0, id: 100 + row * 6 + c))
        } }
        return out
    }
    /// Two covers made for entries the page's call left unjudged, at opposite corners of it, so their call is the page's.
    let covers = [CGRect(x: 10, y: 20, width: 330, height: 130), CGRect(x: 680, y: 560, width: 330, height: 130)]

    struct Outcome { var lifted: Double?; var judgements: Int; var calls: [DisplayPipeline.RecheckCall]; var coverEntries: [Set<String>] }

    func run(before: Bool) -> Outcome {
        let judge = RuleJudge.vm(pictures: pictures())
        var sim = ScreenSim(display: d, judge: judge, windows: windows)
        sim.p.rulesBeforeGroupOnlyOver = before
        sim.clockEvery = nil
        sim.full()
        _ = sim.settle(limit: 300)
        let call = CGRect(x: 0, y: 0, width: 1024, height: 738)
        for r in covers {
            var h = DisplayPipeline.Held(target: Self.page, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: call)
            h.lastGlobal = r.offsetBy(dx: 0, dy: 30)
            sim.p.held.append(h)
        }
        let t0 = sim.t, j0 = judge.judgements
        var calls: [DisplayPipeline.RecheckCall] = [], coverEntries: [Set<String>] = [], last = sim.p.runSerial
        judge.onCall = { area, _, v in
            guard area.w >= 1000 else { return }
            coverEntries = covers.map { r in
                let g = PixelRect(x: Int(r.minX), y: Int(r.minY) + 30, w: Int(r.width), h: Int(r.height))
                return Set(v.regions.filter { $0.rect.intersects(g) }.map { "\($0.pass) \($0.rect)" })
            }
        }
        sim.change(PixelRect(x: 0, y: 0, w: 1, h: 1))
        while sim.t < t0 + 120 {
            sim.step()
            if sim.p.runSerial != last { last = sim.p.runSerial; calls += sim.p.lastRechecks.filter { $0.kind == .group } }
            if !sim.p.held.contains(where: { $0.target == Self.page }) { return Outcome(lifted: sim.t - t0, judgements: judge.judgements - j0, calls: calls, coverEntries: coverEntries) }
        }
        return Outcome(lifted: nil, judgements: judge.judgements - j0, calls: calls, coverEntries: coverEntries)
    }

    @Test func theGroupCallJudgesOnlyWhatIsOverItsCovers() {
        let o = run(before: false), b = run(before: true)
        print("group only over covers: lifted \(o.lifted ?? -1) s, \(o.judgements) judgements; rule before \(b.lifted ?? -1) s, \(b.judgements)")
        #expect(!o.calls.isEmpty && !b.calls.isEmpty)
        // Every entry of the call is over a cover (its whole pass, over all of the call's area, among them).
        #expect(o.calls.allSatisfy { $0.entries == $0.entriesOver }, "\(o.calls.prefix(3).map { ($0.entries, $0.entriesOver) })")
        #expect(b.calls.contains { $0.entries > $0.entriesOver }, "the rule before judges entries beside the covers too: \(b.calls.prefix(3).map { ($0.entries, $0.entriesOver) })")
        // The entries over each cover are the same.
        #expect(o.coverEntries == b.coverEntries && !o.coverEntries.isEmpty && o.coverEntries.allSatisfy { !$0.isEmpty })
        #expect(o.lifted != nil && b.lifted != nil)
        #expect(o.judgements < b.judgements, "fewer judgements: \(o.judgements) against \(b.judgements)")
        // Lifted within a look of the rule before (the looks fall at other times once the calls cost less).
        #expect(o.lifted! <= b.lifted! + Register.TICK, "lifted \(o.lifted!) s against \(b.lifted!) s")
    }
}
