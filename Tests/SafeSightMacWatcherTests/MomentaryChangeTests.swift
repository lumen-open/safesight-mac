// SPDX-License-Identifier: Apache-2.0
// `MOMENTARY_CHANGE_KEEPS_ROUNDS` (the founder's decision of 5 December 2026, off by default): a change under a cover made
// for entries left unjudged sets its count aside for at most `TIME_TO_COVER`, and the count comes back only when exactly
// what it hid comes back, after only pictures judged clean under it. Each condition is tested by breaking it alone: the
// count must not come back. Synthetic pixels and a scripted judge only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct MomentaryChangeTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    let target = JudgeTarget.window(number: 10, ownerPID: 500)
    let coverRect = CGRect(x: 100, y: 100, width: 100, height: 40)
    let coverPx = PixelRect(x: 100, y: 100, w: 100, h: 40)
    var snap: WindowSnapshot { Fixtures.oneWindow(d.bounds) }

    /// What the judge answers for the picture now shown.
    enum Answer { case clean, unjudged, flagged, hot, earlier }

    /// One cover, made for entries left unjudged, with `clean` clean rounds over what it hides (`a`, a plain screen).
    final class Scene {
        let p: DisplayPipeline
        var answer: Answer = .clean
        let judge: VerdictScript
        init(_ d: DisplayDescriptor, momentary: Bool?) {
            var answerNow: () -> Answer = { .clean }
            judge = VerdictScript { area in
                switch answerNow() {
                case .clean: return VerdictScript.clean(area)
                case .earlier:
                    return FrameVerdict(regions: [RegionVerdict(rect: area, display: .clear, reason: .judgedEarlier, pass: .whole)],
                                        coverWindow: false, strike: false, hot: false, judgements: 0, overloaded: 0)
                case .hot:
                    var v = VerdictScript.clean(area); v.hot = true; return v
                case .unjudged:
                    return FrameVerdict(regions: [RegionVerdict(rect: area, display: .cover, reason: .overload, pass: .whole)],
                                        coverWindow: false, strike: false, hot: false, judgements: 0, overloaded: 1)
                case .flagged:
                    return FrameVerdict(regions: [RegionVerdict(rect: area, display: .cover, reason: .bothFamilies, pass: .whole)],
                                        coverWindow: false, strike: false, hot: false, judgements: 2, overloaded: 0)
                }
            }
            p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
            p.momentaryForTests = momentary
            answerNow = { [unowned self] in self.answer }
        }
    }

    var a: RGBAImage { Fixtures.blank(600, 400) }
    func picture(_ seed: UInt32) -> RGBAImage {
        var img = Fixtures.blank(600, 400)
        Fixtures.paint(&img, coverPx, channel: nil, seed: seed)
        return img
    }

    func scene(momentary: Bool? = true, clean: Int = 2, configure: (inout DisplayPipeline.Held) -> Void = { _ in }) -> Scene {
        let s = Scene(d, momentary: momentary)
        _ = s.p.process(Fixtures.frame(a, display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var h = DisplayPipeline.Held(target: target, rel: coverRect, whole: false, kind: .plain, clean: clean, fromOverload: true)
        configure(&h)
        s.p.held = [h]
        return s
    }

    @discardableResult
    func show(_ s: Scene, _ img: RGBAImage, at t: TimeInterval, answer: Answer = .clean, snapshot: WindowSnapshot? = nil) -> CoverPlan {
        s.answer = answer
        return s.p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [coverPx], t: t), snapshot: snapshot ?? snap, now: t)
    }

    func cover(_ s: Scene) -> DisplayPipeline.Held? { s.p.held.first { $0.rel == coverRect } }

    // MARK: The count comes back

    /// A brief other picture, judged clean under the cover, then exactly what it hid: the count comes back (and the look
    /// that shows it again adds its own clean round). Without the rule the count starts again.
    @Test func aBriefCleanPictureThenTheSamePixelsKeepsTheCount() {
        let on = scene()
        show(on, picture(7), at: 0.1)
        #expect(cover(on)?.aside != nil, "set aside while the other picture shows: \(on.p.heldLines)")
        show(on, a, at: 0.2)
        #expect(cover(on)?.clean == 3 && on.p.momentaryKept == 1, "two kept, one more for this look: \(on.p.heldLines)")
        let off = scene(momentary: false)
        show(off, picture(7), at: 0.1)
        show(off, a, at: 0.2)
        #expect(cover(off)?.clean == 1 && off.p.momentaryKept == 0, "without the rule, only this look's round: \(off.p.heldLines)")
    }

    /// While its count is set aside, the cover stays: it cannot lift on it.
    @Test func aCoverNeverLiftsOnACountSetAside() {
        let s = scene(clean: 3)
        let plan = show(s, picture(7), at: 0.1)
        #expect(plan.covers(coverRect), "held while the other picture shows: \(s.p.heldLines)")
        #expect(cover(s)?.clean == 1, "only the other picture's own round counts meanwhile")
    }

    /// Two other pictures in between, each judged clean under it: the count comes back.
    @Test func twoOtherPicturesEachJudgedCleanKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        show(s, picture(8), at: 0.2)
        show(s, a, at: 0.3)
        #expect(s.p.momentaryKept == 1 && cover(s)?.clean == 3, "\(s.p.heldLines)")
    }

    /// The round comes back only with its entries that lie wholly under the cover: those were judged on exactly the
    /// pixels that came back. One reaching outside it is dropped (what it saw outside may have changed meanwhile).
    @Test func onlyRoundEntriesWhollyUnderTheCoverComeBack() {
        let inside = DisplayPipeline.EntryKey(pass: .region, rect: PixelRect(x: 110, y: 105, w: 40, h: 30))
        let reaching = DisplayPipeline.EntryKey(pass: .whole, rect: PixelRect(x: 80, y: 90, w: 200, h: 100))
        let s = scene(configure: { $0.round = [inside, reaching] })
        show(s, picture(7), at: 0.1)
        show(s, a, at: 0.2, answer: .earlier)
        #expect(s.p.momentaryKept == 1 && cover(s)?.clean == 2, "\(s.p.heldLines)")
        #expect(cover(s)?.round == [inside], "\(s.p.heldLines)")
    }

    // MARK: Each condition, broken alone

    /// (a) Late: what it hid comes back after `TIME_TO_COVER`.
    @Test func aLateReturnDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        show(s, a, at: 0.1 + Register.TIME_TO_COVER + 0.05)
        #expect(s.p.momentaryKept == 0 && cover(s)?.clean == 1, "\(s.p.heldLines)")
    }

    /// Late, with no frame in between: the count is given up when the time is past, even at a look with nothing new.
    @Test func aCountSetAsideIsGivenUpWhenItsTimeIsPast() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        _ = s.p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: 0.7), snapshot: snap, now: 0.7)
        #expect(cover(s)?.aside == nil, "\(s.p.heldLines)")
    }

    /// (a) Nearly, but not exactly, the same pixels: one byte differs under the cover.
    @Test func nearlyTheSamePixelsDoNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        var near = a
        near.pixels[((coverPx.y + 20) * 600 + coverPx.x + 50) * 4] ^= 1
        show(s, near, at: 0.2)
        #expect(s.p.momentaryKept == 0 && cover(s)?.clean == 1, "\(s.p.heldLines)")
    }

    /// (b) The other picture was never judged (left unjudged under the cover).
    @Test func anUnjudgedPictureInBetweenDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1, answer: .unjudged)
        show(s, a, at: 0.2)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
        #expect((cover(s)?.clean ?? 0) <= 1, "\(s.p.heldLines)")
    }

    /// (b) One of two other pictures was never judged.
    @Test func oneUnjudgedPictureOfTwoDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        show(s, picture(8), at: 0.2, answer: .unjudged)
        show(s, a, at: 0.3)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// (b) The first of two other pictures was never judged, the second was.
    @Test func anUnjudgedPictureBeforeAJudgedOneDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1, answer: .unjudged)
        show(s, picture(8), at: 0.2)
        show(s, a, at: 0.3)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// (b) and (d) The other picture is flagged: the cover is ever flagged from then on, and keeps no count again.
    @Test func aFlaggedPictureInBetweenDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1, answer: .flagged)
        show(s, a, at: 0.2)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
        #expect(s.p.held.contains { $0.everFlagged && $0.rel.intersects(coverRect) }, "\(s.p.heldLines)")
    }

    /// (c) Its window turned hot meanwhile (the other picture judged clean, but in a hot window).
    @Test func aHotWindowDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1, answer: .hot)
        show(s, a, at: 0.2)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// (c) A flag elsewhere over the cover (a flag's cover that overlaps it) meanwhile.
    @Test func aFlagsCoverOverItDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        s.p.held.append(DisplayPipeline.Held(target: target, rel: CGRect(x: 180, y: 120, width: 60, height: 60), whole: false, kind: .plain, clean: 0))
        show(s, a, at: 0.2)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// (d) A cover ever flagged, a flag's own cover, a cover where moved content went, one a scrolled copy merged into,
    /// and one that moved with scrolled content: none sets its count aside.
    @Test func coversThatWereFlaggedOrMovedKeepNoCount() {
        let marks: [(String, (inout DisplayPipeline.Held) -> Void)] = [
            ("ever flagged", { $0.everFlagged = true }),
            ("a flag's cover", { $0.fromOverload = false }),
            ("where moved content went", { $0.fromMotion = true }),
            ("a scrolled copy merged in", { $0.scrolledInto = true }),
            ("moved with content", { $0.movedRun = 0 }),
            ("found flagged", { $0.flaggedAt = CGRect(x: 100, y: 100, width: 100, height: 40); $0.flaggedWhen = 0 }),
        ]
        for (name, mark) in marks {
            let s = scene(configure: mark)
            show(s, picture(7), at: 0.1)
            show(s, a, at: 0.2)
            #expect(s.p.momentaryKept == 0, "\(name): \(s.p.heldLines)")
        }
    }

    /// A third other picture in between, each judged clean: the count is given up.
    @Test func aThirdOtherPictureDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        show(s, picture(8), at: 0.15)
        show(s, picture(9), at: 0.2)
        show(s, a, at: 0.25)
        #expect(s.p.momentaryKept == 0 && cover(s)?.clean == 1, "\(s.p.heldLines)")
    }

    /// Its window moved meanwhile (and back): what it hid may come back only where it stood, so the count is given up.
    @Test func aWindowThatMovedMeanwhileDoesNotKeepTheCount() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        let moved = WindowSnapshot(windows: [WindowInfo(number: 10, ownerPID: 500, layer: 0, bounds: CGRect(x: 0, y: 0, width: 600, height: 399))], time: 0)
        show(s, picture(7), at: 0.15, snapshot: moved)
        show(s, a, at: 0.2, snapshot: moved)
        #expect(s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// A cover larger than a megapixel sets no count aside (its pixels are not hashed).
    @Test func aCoverOverAMegapixelKeepsNoCount() {
        let big = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1200, height: 1000))
        let s = Scene(big, momentary: true)
        let plain = Fixtures.blank(1200, 1000)
        let snapBig = Fixtures.oneWindow(big.bounds)
        _ = s.p.process(Fixtures.frame(plain, display: big, scale: 1, t: 0), snapshot: snapBig, now: 0)
        let r = PixelRect(x: 50, y: 20, w: 1100, h: 960)
        s.p.held = [DisplayPipeline.Held(target: target, rel: CGRect(x: 50, y: 20, width: 1100, height: 960), whole: false, kind: .plain, clean: 2, fromOverload: true)]
        var other = plain
        Fixtures.paint(&other, PixelRect(x: 100, y: 100, w: 100, h: 40), channel: nil, seed: 7)
        _ = s.p.process(Fixtures.frame(other, display: big, scale: 1, dirty: [r], t: 0.1), snapshot: snapBig, now: 0.1)
        _ = s.p.process(Fixtures.frame(plain, display: big, scale: 1, dirty: [r], t: 0.2), snapshot: snapBig, now: 0.2)
        #expect(s.p.momentarySetAside == 0 && s.p.momentaryKept == 0, "\(s.p.heldLines)")
    }

    /// Anything else that ends a count (here its window leaving the list) gives up the count set aside too.
    @Test func aCountEndedOtherwiseIsNotBroughtBack() {
        let s = scene()
        show(s, picture(7), at: 0.1)
        s.p.held[0].clean = 0
        #expect(s.p.held[0].aside == nil, "ending the count gives up the one set aside")
    }

    /// Off by default (until an independent review and a live run), and switched off nothing is set aside.
    @Test func offByDefaultAndSwitchedOffNothingIsSetAside() {
        #expect(!Register.MOMENTARY_CHANGE_KEEPS_ROUNDS)
        for momentary in [nil, false] as [Bool?] {
            let s = scene(momentary: momentary)
            show(s, picture(7), at: 0.1)
            show(s, a, at: 0.2)
            #expect(s.p.momentarySetAside == 0 && s.p.momentaryKept == 0 && cover(s)?.clean == 1, "\(String(describing: momentary)): \(s.p.heldLines)")
        }
    }

    // MARK: A clean picture alternating with a flagged one

    /// A clean picture shown for three looks, then a flagged one for one look, again and again: the cover never lifts,
    /// with the rule on or off.
    @Test func aCleanPictureAlternatingWithAFlaggedOneNeverLifts() {
        for momentary in [true, false] {
            let s = scene(momentary: momentary, clean: 3)
            var t = 0.0
            var uncovered: [Double] = []
            for _ in 0..<15 {
                t += 0.1
                if !show(s, picture(7), at: t, answer: .flagged).covers(coverRect) { uncovered.append(t) }
                for _ in 0..<3 {
                    t += 0.1
                    if !show(s, a, at: t).covers(coverRect) { uncovered.append(t) }
                }
            }
            #expect(uncovered.isEmpty, "momentary \(momentary): uncovered at \(uncovered): \(s.p.heldLines)")
            #expect(s.p.momentaryKept == 0)
        }
    }

    /// What is given up, pinned: a clean picture shown for three looks, then another clean one for one look, again and
    /// again. Without the rule the cover never lifts (no four clean rounds of a still picture); with it, it lifts on the
    /// first picture's rounds, the brief one judged clean once at each showing.
    @Test func aCleanPictureAlternatingWithABriefCleanOneLiftsOnlyWithTheRule() {
        for momentary in [true, false] {
            let s = scene(momentary: momentary, clean: 0)
            var t = 0.0
            var lifted = false
            for _ in 0..<15 {
                t += 0.1
                if !show(s, picture(7), at: t).covers(coverRect) { lifted = true }
                for _ in 0..<3 {
                    t += 0.1
                    if !show(s, a, at: t).covers(coverRect) { lifted = true }
                }
            }
            #expect(lifted == momentary, "momentary \(momentary): \(s.p.heldLines)")
        }
    }

    // MARK: Cost

    /// Hashing is bounded: a picture that changes at every frame under a cover with a count sets it aside at most about
    /// twice a second, and a look stays cheap.
    @Test func aPictureChangingAtEveryFrameIsHashedRarely() {
        let s = scene()
        var t = 0.0
        var setAside = 0
        var wasAside = false
        for k in 0..<60 {
            t += 1.0 / 30
            show(s, picture(UInt32(100 + k)), at: t)
            let now = cover(s)?.aside != nil
            if now && !wasAside { setAside += 1 }
            wasAside = now
        }
        #expect(setAside <= 5, "set aside \(setAside) times in two seconds")
        let big = Fixtures.blank(1024, 1024)
        let start = Date()
        for _ in 0..<200 { _ = DisplayPipeline.digest(big, PixelRect(x: 0, y: 0, w: 1024, h: 256)) }
        let ms = Date().timeIntervalSince(start) * 1000 / 200
        #expect(ms < 20, "one digest of a quarter-megapixel cover: \(ms) ms")
    }
}
