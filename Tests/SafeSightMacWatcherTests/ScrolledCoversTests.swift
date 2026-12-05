// SPDX-License-Identifier: Apache-2.0
// Covers of scrolled content counted by a larger call (`Register.SCROLLED_COVERS_COUNT_INSIDE`, the founder's decision of
// 5 December 2026), and the rules before it (`rulesBeforeScrollCovers`). A page of texture scrolls in the top 300 rows of
// a 600 by 400 frame; synthetic rectangles and noise only; time is simulated.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

/// These tests pin the rules as shipped (both constants on) against the rules before (the pipeline's test flags). With
/// either constant set to false the rules before are all there is, and the suite is skipped.
@Suite(.enabled(if: Register.SCROLLED_COVERS_COUNT_INSIDE && Register.FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY))
struct ScrolledCoversTests {
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 600, height: 400))
    let t = JudgeTarget.window(number: 10, ownerPID: 500)
    /// The cover over content that scrolls, and where its content goes (painted over, so it did not simply move).
    let source = CGRect(x: 100, y: 100, width: 100, height: 40)
    let copyPlace = CGRect(x: 100, y: 120, width: 100, height: 40)
    let scrolled = PixelRect(x: 0, y: 0, w: 600, h: 300)

    /// A clean judge, and one that flags only when it looks closely (a call no bigger than 120 points a side).
    static func clean() -> VerdictScript { VerdictScript { VerdictScript.clean($0) } }

    /// The page at offset 200, judged; one cover held over `source` (`sourceKind`); then the page scrolls by 20 rows with
    /// the content under the cover not simply moved, so a copy is made where it went. Returns the pipeline after that look.
    enum SourceKind { case unjudged, flag }
    func scroll(_ judge: VerdictScript, before: Bool, sourceKind: SourceKind = .unjudged,
                sourceCall: CGRect = CGRect(x: 0, y: 0, width: 600, height: 300)) -> DisplayPipeline {
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        p.rulesBeforeScrollCovers = before
        let snap = Fixtures.oneWindow(d.bounds)
        let page = UsableCoversTests.texturedPage()
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 200), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        p.held = [DisplayPipeline.Held(target: t, rel: source, whole: false, kind: .plain, clean: 0, fromOverload: sourceKind == .unjudged,
                                       call: sourceKind == .unjudged ? sourceCall : nil)]
        var img = UsableCoversTests.scrolledFrame(page, offset: 180)
        Fixtures.paint(&img, PixelRect(x: 100, y: 120, w: 100, h: 40), channel: nil, seed: 99)
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [scrolled], t: 0.1), snapshot: snap, now: 0.1)
        return p
    }
    func copyIndex(_ p: DisplayPipeline) -> Int? { p.held.firstIndex { $0.rel == copyPlace } }
    func idle(_ p: DisplayPipeline, at time: Double) -> CoverPlan {
        p.process(CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: time), snapshot: Fixtures.oneWindow(d.bounds), now: time)
    }
    /// Calls made exactly over the copy's place (at its own size, whatever kind of call made them).
    func ownCalls(_ judge: VerdictScript) -> Int { judge.calls.filter { $0 == PixelRect(x: 100, y: 120, w: 100, h: 40) }.count }
    /// Calls of step 3b in the last look that judged one cover on its own (not a group's call).
    func coverCalls(_ p: DisplayPipeline) -> Int { p.lastRechecks.filter { $0.kind != .group }.count }

    /// An unflagged cover made where scrolled content went is lifted by the larger call it is grouped in, with no call of
    /// its own; with the rules before, it took calls of its own size.
    @Test(arguments: [false, true]) func anUnflaggedScrolledCoverIsLiftedByAGroupCall(before: Bool) {
        let judge = Self.clean()
        let p = scroll(judge, before: before)
        #expect(copyIndex(p).map { p.held[$0].fromMotion && !p.held[$0].everFlagged } == true, "a copy where the content went: \(p.heldLines)")
        var groupCalls = 0, own = 0
        var plan = p.lastPlan
        for k in 1...8 {
            plan = idle(p, at: 0.1 + 0.5 * Double(k))
            groupCalls += p.lastRechecks.filter { $0.kind == .group }.count
            own += coverCalls(p)
        }
        #expect(!plan.touches(copyPlace), "lifted once judged clean four times: \(p.heldLines)")
        if before {
            #expect(own >= 3, "before: a call of its own every round (\(own) calls)")
        } else {
            #expect(own == 0, "no call of its own: \(own)")
            #expect(groupCalls >= 3, "counted by group calls: \(groupCalls)")
        }
    }

    /// Where the content of a flag's cover went is a flag's cover too: it is judged at its own size every round, and a
    /// picture flagged up close stays covered.
    @Test func aCopyOfAFlagsCoverNeedsItsOwnSizeCalls() {
        let judge = UsableCoversTests.zoomJudge()
        let p = scroll(judge, before: false, sourceKind: .flag)
        #expect(copyIndex(p).map { p.held[$0].everFlagged } == true, "marked as a flag's: \(p.heldLines)")
        var plan = p.lastPlan
        for k in 1...12 { plan = idle(p, at: 0.1 + 0.5 * Double(k)) }
        #expect(plan.covers(copyPlace), "flagged up close, it stays covered: \(p.heldLines)")
        #expect(ownCalls(judge) >= 2, "judged at its own size: \(ownCalls(judge)) calls")
    }

    /// A scrolled copy that lands on a flag's cover, or one merged into a cover once flagged, leaves a cover that is
    /// judged at its own size (not counted inside a larger call).
    @Test func aScrolledCoverMergedWithAFlaggedCoverIsNotCountedInside() {
        let p = DisplayPipeline(display: d, judger: Self.clean(), budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        var copy = DisplayPipeline.Held(target: t, rel: copyPlace, whole: false, kind: .plain, clean: 0)
        copy.fromMotion = true
        #expect(copy.countableInsideScrolled, "a copy alone may be counted inside")
        var blurCopy = copy
        blurCopy.kind = .blur(BlurTile(columns: 1, rows: 1, rgba: [9, 9, 9, 255]))
        #expect(!blurCopy.countableInsideScrolled, "only a plain cover where scrolled content went")
        // On exactly the place of a flag's cover (made for a flag, neither for unjudged entries nor where content went).
        let flagCover = DisplayPipeline.Held(target: t, rel: copyPlace, whole: false, kind: .plain, clean: 0)
        for pair in [(copy, flagCover), (flagCover, copy)] {
            p.held = [pair.0, pair.1]
            p.mergeDuplicates()
            #expect(p.held.count == 1 && !p.countable(0), "one cover, not counted inside: \(p.heldLines)")
        }
        // Into a larger cover for unjudged entries that was once flagged.
        var container = DisplayPipeline.Held(target: t, rel: CGRect(x: 50, y: 50, width: 300, height: 200), whole: false, kind: .plain, clean: 2, fromOverload: true)
        container.everFlagged = true
        p.held = [container]
        p.merge(copy)
        #expect(p.held.count == 1 && p.held[0].clean == 0 && !p.countable(0), "the copy joins it, its count starts again, still a flag's: \(p.heldLines)")
        // Into one never flagged: its count starts again, and it may still be counted inside (from the next look).
        container.everFlagged = false
        p.held = [container]
        p.merge(copy)
        #expect(p.held.count == 1 && p.held[0].clean == 0 && p.held[0].scrolledInto && !p.held[0].everFlagged, "\(p.heldLines)")
        #expect(p.held[0].countableInsideScrolled && !p.countable(0), "countable, but not in the look the copy joined it")
    }

    /// A flag found later over a cover counted inside a larger call makes it a flag's cover, starts its count again, and
    /// from then on it is judged at its own size.
    @Test func aFlagFoundLaterMakesACountedCoverAFlagsCover() {
        var flagging = false
        let judge = VerdictScript { area in
            var v = VerdictScript.clean(area)
            if flagging, area.intersection(PixelRect(x: 120, y: 125, w: 20, h: 20)) == PixelRect(x: 120, y: 125, w: 20, h: 20) {
                v.regions.append(RegionVerdict(rect: PixelRect(x: 120, y: 125, w: 20, h: 20), display: .cover, reason: .bothFamilies, pass: .region))
            }
            return v
        }
        let p = scroll(judge, before: false)
        _ = idle(p, at: 0.6); _ = idle(p, at: 1.1)
        guard let i = copyIndex(p) else { Issue.record("no copy: \(p.heldLines)"); return }
        #expect(p.held[i].clean >= 1 && !p.held[i].everFlagged, "counted by the larger call so far: \(p.heldLines)")
        flagging = true
        _ = idle(p, at: 1.6)
        flagging = false
        guard let j = copyIndex(p) else { Issue.record("the copy lifted: \(p.heldLines)"); return }
        #expect(p.held[j].everFlagged && p.held[j].clean == 0, "a flag's cover now, its count started again: \(p.heldLines)")
        var own = 0
        var grouped = false
        // (A cover found flagged is judged again on its own once something changed, or after `RECHECK_FLAGGED_EVERY`.)
        for k in 1...10 {
            _ = idle(p, at: 1.6 + 0.5 * Double(k)); own += coverCalls(p)
            if let c = copyIndex(p), p.lastRechecks.contains(where: { $0.kind == .group }), p.countable(c) { grouped = true }
        }
        #expect(own >= 1 && !grouped, "judged by calls of its own from then on, never counted inside: \(own) calls")
    }

    /// In the look its content moved in, a cover is not counted by a larger call: the copy made by the scroll has no clean
    /// judgement after that look, though the window's call judged its place clean.
    @Test func aCoverIsNotCountedInTheLookItsContentMovedIn() {
        let p = scroll(Self.clean(), before: false)
        guard let i = copyIndex(p) else { Issue.record("no copy: \(p.heldLines)"); return }
        #expect(p.held[i].clean == 0 && p.held[i].movedRun == p.runSerial, "not counted in that look: \(p.heldLines)")
        _ = idle(p, at: 0.6)
        #expect(copyIndex(p).map { p.held[$0].clean } == 1, "counted from the next: \(p.heldLines)")
    }

    /// A cover that moves with its content is not counted by a larger call in that look either.
    @Test func aCoverMovedWithItsContentIsNotCountedInThatLook() {
        let p = DisplayPipeline(display: d, judger: Self.clean(), budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        let page = UsableCoversTests.texturedPage()
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 200), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        p.held = [DisplayPipeline.Held(target: t, rel: source, whole: false, kind: .plain, clean: 0, fromOverload: true,
                                       call: CGRect(x: 0, y: 0, width: 600, height: 300))]
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 180), display: d, scale: 1, dirty: [scrolled], t: 0.1),
                      snapshot: snap, now: 0.1)
        guard let i = copyIndex(p) else { Issue.record("the cover did not move with its content: \(p.heldLines)"); return }
        #expect(p.held[i].clean == 0 && p.held[i].movedRun == p.runSerial, "not counted in that look: \(p.heldLines)")
        _ = idle(p, at: 0.6)
        #expect(copyIndex(p).map { p.held[$0].clean } == 1, "counted from the next: \(p.heldLines)")
    }

    /// A flag found in the look content moved by a call made to judge other covers again (step 3b), over where a cover's
    /// content went, marks the copy made there too. Here the window's own call finds the place clean and only a group
    /// call over the whole window (for two covers below the page) flags a picture over the copy, as a borderline picture
    /// can in one call and not another. The copy is then judged at its own size, and a picture flagged up close stays
    /// covered. As with the rules before.
    @Test(arguments: [false, true]) func aGroupCallFlagInTheLookContentMovedMarksTheCopy(before: Bool) {
        let went = CGRect(x: 100, y: 180, width: 100, height: 40), fl = PixelRect(x: 160, y: 190, w: 20, h: 20)
        var moveLook = false
        let zoom = UsableCoversTests.zoomJudge()
        let judge = VerdictScript { area in
            guard moveLook else { return zoom.answer(area) }
            var v = VerdictScript.clean(area)
            if area == PixelRect(x: 0, y: 0, w: 600, h: 400) {
                v.regions.append(RegionVerdict(rect: fl, display: .cover, reason: .bothFamilies, pass: .region))
            }
            return v
        }
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        p.rulesBeforeScrollCovers = before
        let snap = Fixtures.oneWindow(d.bounds)
        let page = UsableCoversTests.texturedPage()
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 200), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        let windowCall = CGRect(x: 0, y: 0, width: 600, height: 400)
        var a = DisplayPipeline.Held(target: t, rel: source, whole: false, kind: .plain, clean: 0, fromOverload: true,
                                     call: CGRect(x: 0, y: 0, width: 600, height: 300))
        a.lastGlobal = source
        // Two covers below the page, far apart, made by a call over the whole window and judged again as a group over it.
        // They need more rounds than the copy, so the group is never the copy alone (judged then over its own box).
        var g1 = DisplayPipeline.Held(target: t, rel: CGRect(x: 0, y: 320, width: 40, height: 40), whole: false, kind: .plain, clean: -3,
                                      fromOverload: true, call: windowCall)
        g1.lastGlobal = g1.rel
        var g2 = DisplayPipeline.Held(target: t, rel: CGRect(x: 560, y: 320, width: 40, height: 40), whole: false, kind: .plain, clean: -3,
                                      fromOverload: true, call: windowCall)
        g2.lastGlobal = g2.rel
        p.held = [a, g1, g2]
        var img = UsableCoversTests.scrolledFrame(page, offset: 120)
        Fixtures.paint(&img, PixelRect(x: 100, y: 180, w: 20, h: 10), channel: nil, seed: 99)
        moveLook = true
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [scrolled], t: 0.1), snapshot: snap, now: 0.1)
        moveLook = false
        guard let i = p.held.firstIndex(where: { $0.rel == went }) else { Issue.record("no copy: \(p.heldLines)"); return }
        if !before { #expect(p.held[i].everFlagged, "a picture was flagged over the copy: \(p.heldLines)") }
        var plan = p.lastPlan
        for k in 1...10 { plan = idle(p, at: 0.1 + 0.5 * Double(k)) }
        #expect(plan.covers(went), "flagged up close, it stays covered: \(p.heldLines)")
    }

    /// A flag found by the window's call in the look content moved, over where a cover's content went and nowhere its
    /// source stood, marks the copy made there as once flagged: it is not counted in that look, but the flag still reaches
    /// it. Here a fast scroll (80 rows) takes one cover's content to a copy and moves its neighbour with its content; the
    /// flag lies over the copy and the moved neighbour, and the flag's own cover merges into the neighbour. The copy is then
    /// judged at its own size, and a picture flagged up close stays covered. As with the rules before.
    @Test(arguments: [false, true]) func aFlagInTheLookContentMovedMarksWhereItWent(before: Bool) {
        let went = CGRect(x: 100, y: 180, width: 100, height: 40), neighbour = CGRect(x: 150, y: 120, width: 40, height: 40)
        let flag = PixelRect(x: 160, y: 190, w: 20, h: 20)
        var flagNow = false
        let zoom = UsableCoversTests.zoomJudge()
        let judge = VerdictScript { area in
            guard flagNow else { return zoom.answer(area) }
            var v = VerdictScript.clean(area)
            if area.intersection(flag) == flag { v.regions.append(RegionVerdict(rect: flag, display: .cover, reason: .bothFamilies, pass: .region)) }
            return v
        }
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        p.rulesBeforeScrollCovers = before
        let snap = Fixtures.oneWindow(d.bounds)
        let page = UsableCoversTests.texturedPage()
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 200), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        let pageCall = CGRect(x: 0, y: 0, width: 600, height: 300)
        p.held = [source, neighbour].map { r in
            var h = DisplayPipeline.Held(target: t, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: pageCall)
            h.lastGlobal = r
            return h
        }
        var img = UsableCoversTests.scrolledFrame(page, offset: 120)
        Fixtures.paint(&img, PixelRect(x: 100, y: 180, w: 20, h: 10), channel: nil, seed: 99)
        flagNow = true
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [scrolled], t: 0.1), snapshot: snap, now: 0.1)
        flagNow = false
        guard let i = p.held.firstIndex(where: { $0.rel == went }) else { Issue.record("no copy: \(p.heldLines)"); return }
        #expect(p.held[i].fromMotion && p.held[i].everFlagged && p.held[i].clean == 0, "the copy is a flag's cover: \(p.heldLines)")
        let callsBefore = judge.calls.count
        var plan = p.lastPlan
        for k in 1...10 { plan = idle(p, at: 0.1 + 0.5 * Double(k)) }
        let own = judge.calls[callsBefore...].filter { $0 == PixelRect(x: 100, y: 180, w: 100, h: 40) }.count
        #expect(plan.covers(went) && own >= 1, "judged at its own size (\(own) calls) and flagged there, it stays covered: \(p.heldLines)")
    }

    /// The same, where the copy is partly behind another window (so the window's call does not count it, as on main): the
    /// window's flag over the part on show still marks it, though the copy's own call in that look finds nothing there.
    @Test func aFlagInTheLookContentMovedMarksACopyPartlyBehindAWindow() {
        let went = CGRect(x: 100, y: 180, width: 100, height: 40), neighbour = CGRect(x: 150, y: 120, width: 40, height: 40)
        let flag = PixelRect(x: 160, y: 190, w: 20, h: 20)
        var flagNow = false
        let judge = VerdictScript { area in
            var v = VerdictScript.clean(area)
            // Flagged only in the window's call (in the context of the page), so that no call over the copy alone finds it.
            if flagNow, area.w >= 300, area.intersection(flag) == flag {
                v.regions.append(RegionVerdict(rect: flag, display: .cover, reason: .bothFamilies, pass: .region))
            }
            return v
        }
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        // A small window in front of the page, over the right end of where the content goes.
        let snap = WindowSnapshot(windows: [WindowInfo(number: 11, ownerPID: 501, layer: 0, bounds: CGRect(x: 180, y: 170, width: 80, height: 60)),
                                            WindowInfo(number: 10, ownerPID: 500, layer: 0, bounds: d.bounds)], time: 0)
        let page = UsableCoversTests.texturedPage()
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(page, offset: 200), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        let pageCall = CGRect(x: 0, y: 0, width: 600, height: 300)
        p.held = [source, neighbour].map { r in
            var h = DisplayPipeline.Held(target: t, rel: r, whole: false, kind: .plain, clean: 0, fromOverload: true, call: pageCall)
            h.lastGlobal = r
            return h
        }
        var img = UsableCoversTests.scrolledFrame(page, offset: 120)
        Fixtures.paint(&img, PixelRect(x: 100, y: 180, w: 20, h: 10), channel: nil, seed: 99)
        flagNow = true
        _ = p.process(Fixtures.frame(img, display: d, scale: 1, dirty: [scrolled], t: 0.1), snapshot: snap, now: 0.1)
        guard let i = p.held.firstIndex(where: { $0.target == t && $0.rel == went }) else { Issue.record("no copy: \(p.heldLines)"); return }
        #expect(!p.shownWhole(p.held[i], snap, p.visibleByTarget(snap)), "partly behind the small window: \(p.heldLines)")
        // (Its own call in that look, which found nothing, may count a round: a call of its own size counts.)
        #expect(p.held[i].everFlagged && !p.countable(i), "the copy is a flag's cover: \(p.heldLines)")
    }

    /// A cover ever flagged has its clean rounds only from calls of its own size (`FLAGGED_COVERS_ROUNDS_OWN_SIZE_ONLY`):
    /// the full re-judge over its whole window, which holds all of it, does not count one for it. With the rule before, it
    /// did, and a cover three rounds in lifted on it; now it is judged at its own size, where the picture flags.
    @Test(arguments: [false, true]) func aFlaggedCoverHasRoundsOnlyFromCallsOfItsOwnSize(before: Bool) {
        let judge = UsableCoversTests.zoomJudge()
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        p.rulesBeforeFlaggedOwnSize = before
        let snap = Fixtures.oneWindow(d.bounds)
        _ = p.process(Fixtures.frame(Fixtures.blank(600, 400), display: d, scale: 1, t: 0), snapshot: snap, now: 0)
        var flagged = DisplayPipeline.Held(target: t, rel: source, whole: false, kind: .plain, clean: 3)
        flagged.everFlagged = true
        flagged.lastGlobal = source
        p.held = [flagged]
        let callsBefore = judge.calls.count
        let plan = idle(p, at: Register.FULL_REJUDGE_SHOW_FIRST + 0.1)
        let calls = judge.calls[callsBefore...]
        #expect(calls.contains { $0.w * $0.h >= 600 * 400 }, "the full re-judge ran: \(Array(calls))")
        if before {
            #expect(!plan.touches(source), "rule before: the window's call counted its fourth round: \(p.heldLines)")
        } else {
            #expect(plan.covers(source) && p.held.contains { $0.rel == source && $0.clean < Register.VIDEO_VOTE },
                    "not counted by the larger call: \(p.heldLines)")
            #expect(calls.contains(PixelRect(x: 100, y: 100, w: 100, h: 40)), "judged at its own size: \(Array(calls))")
        }
    }

    /// A flag found by a second clean check (step 3c) marks every cover it lies over as once flagged, not only the one its
    /// own cover merges into, so none of them is then counted inside a larger call.
    @Test func aSecondCheckFlagMarksEveryCoverItLiesOver() {
        let flag = PixelRect(x: 120, y: 125, w: 20, h: 10)
        let judge = SecondCheckJudge()
        let p = DisplayPipeline(display: d, judger: judge, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let snap = Fixtures.oneWindow(d.bounds)
        _ = p.process(Fixtures.frame(UsableCoversTests.scrolledFrame(UsableCoversTests.texturedPage(), offset: 200), display: d, scale: 1, t: 0),
                      snapshot: snap, now: 0)
        var unjudged = DisplayPipeline.Held(target: t, rel: source, whole: false, kind: .plain, clean: 2, fromOverload: true,
                                            call: CGRect(x: 0, y: 0, width: 600, height: 300))
        unjudged.lastGlobal = source
        var copy = DisplayPipeline.Held(target: t, rel: copyPlace, whole: false, kind: .plain, clean: 2)
        copy.fromMotion = true; copy.call = unjudged.call; copy.lastGlobal = copyPlace
        p.held = [unjudged, copy]
        var waiting = VerdictScript.clean(PixelRect(x: 0, y: 0, w: 1, h: 1))
        waiting.secondChecksLeft = 1
        p.noteSecondChecks(waiting, now: 0)
        judge.background = FrameVerdict(regions: [RegionVerdict(rect: flag, display: .cover, reason: .bothFamilies, pass: .region)],
                                        coverWindow: false, strike: false, hot: false, judgements: 2, overloaded: 0)
        _ = idle(p, at: 0.5)
        #expect(judge.backgroundCalls >= 1, "a second check ran")
        let under = p.held.indices.filter { p.held[$0].rel.intersects(CGRect(x: 120, y: 125, width: 20, height: 10)) }
        #expect(under.count >= 2 && under.allSatisfy { p.held[$0].everFlagged && p.held[$0].clean == 0 && !p.countable($0) },
                "every cover under the flag is a flag's: \(p.heldLines)")
    }

    /// A flag's cover is made with neither `fromOverload` nor `fromMotion` (and not yet marked `everFlagged`): that is how it
    /// is told from the covers that may be counted inside (`madeForAFlag`). Every kind of flag's cover `covers(from:)`
    /// makes has neither mark, and only a cover for an entry left unjudged has `fromOverload`.
    @Test func aFlagsCoverIsMadeWithNeitherMark() {
        let p = DisplayPipeline(display: d, judger: Self.clean(), budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        let map = CaptureMap(displayBounds: d.bounds, contentRect: CGRect(origin: .zero, size: d.bounds.size), contentScale: 1,
                             scaleFactor: 1, pixelWidth: 600, pixelHeight: 400)!
        let img = UsableCoversTests.scrolledFrame(UsableCoversTests.texturedPage(), offset: 200)
        let picture = PixelRect(x: 40, y: 40, w: 60, h: 60)
        let flags = [RegionVerdict(rect: picture, display: .cover, reason: .bothFamilies, pass: .region),
                     RegionVerdict(rect: PixelRect(x: 0, y: 0, w: 128, h: 128), display: .cover, reason: .bothFamilies, pass: .slice),
                     RegionVerdict(rect: PixelRect(x: 300, y: 200, w: 128, h: 128), display: .cover, reason: .bothFamilies, pass: .slice),
                     RegionVerdict(rect: PixelRect(x: 0, y: 0, w: 600, h: 300), display: .cover, reason: .bothFamilies, pass: .whole),
                     RegionVerdict(rect: PixelRect(x: 200, y: 40, w: 60, h: 60), display: .contain, reason: .bothFamilies, pass: .region)]
        let unjudged = RegionVerdict(rect: PixelRect(x: 400, y: 40, w: 60, h: 60), display: .cover, reason: .overload, pass: .region)
        for (regions, coverWindow) in [(flags, false), ([RegionVerdict](), true)] {
            let v = FrameVerdict(regions: regions + [unjudged], coverWindow: coverWindow, strike: false, hot: false, judgements: 2, overloaded: 1)
            let made = p.covers(from: v, target: t, origin: .zero, img: img, map: map, callArea: CGRect(x: 0, y: 0, width: 600, height: 300),
                                visibleBox: d.bounds)
            let forFlags = made.filter { $0.rel != CGRect(x: 400, y: 40, width: 60, height: 60) }
            #expect(!forFlags.isEmpty && forFlags.allSatisfy { $0.madeForAFlag && !$0.countableInside && !$0.countableInsideScrolled },
                    "\(forFlags.map { ($0.rel, $0.whole, $0.fromOverload, $0.fromMotion) })")
            #expect(made.filter { !$0.madeForAFlag }.allSatisfy { $0.fromOverload && $0.rel == CGRect(x: 400, y: 40, width: 60, height: 60) })
        }
    }

    /// A copy is judged with the call over the area its content moved in, not the call its source was made by: a cover
    /// made by a call over its own place alone, scrolled out of that place, is still grouped and lifted with no call of its own.
    @Test func aCopyTakesTheCallOverWhereItsContentMoved() {
        let judge = Self.clean()
        let p = scroll(judge, before: false, sourceCall: source)
        guard let i = copyIndex(p) else { Issue.record("no copy: \(p.heldLines)"); return }
        #expect(p.held[i].call.map { $0.contains(copyPlace) && $0.contains(CGRect(x: 0, y: 0, width: 600, height: 300)) } == true, "the moved area's call: \(p.heldLines)")
        var own = 0
        var plan = p.lastPlan
        for k in 1...8 { plan = idle(p, at: 0.1 + 0.5 * Double(k)); own += coverCalls(p) }
        #expect(!plan.touches(copyPlace) && own == 0, "lifted by group calls only: \(own) calls of its own, \(p.heldLines)")
    }

    /// With the switch off (`rulesBeforeScrollCovers`), the rules before: a copy merged into a cover marks it ever
    /// flagged, a copy is never counted inside, and nothing records a move.
    @Test func theRulesBeforeAreRestoredExactly() {
        let p = DisplayPipeline(display: d, judger: Self.clean(), budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        p.rulesBeforeScrollCovers = true
        var copy = DisplayPipeline.Held(target: t, rel: copyPlace, whole: false, kind: .plain, clean: 0)
        copy.fromMotion = true
        let container = DisplayPipeline.Held(target: t, rel: CGRect(x: 50, y: 50, width: 300, height: 200), whole: false, kind: .plain, clean: 2, fromOverload: true)
        p.held = [container]
        p.merge(copy)
        #expect(p.held[0].everFlagged && !p.held[0].scrolledInto && p.held[0].movedRun == nil, "\(p.heldLines)")
        p.held = [copy]
        #expect(!p.countable(0), "a copy is never counted inside")
        let q = scroll(Self.clean(), before: true)
        #expect(q.held.allSatisfy { $0.movedRun == nil && !$0.scrolledInto }, "\(q.heldLines)")
        #expect(copyIndex(q).map { q.held[$0].call == CGRect(x: 0, y: 0, width: 600, height: 300) && !q.countable($0) } == true,
                "the copy keeps the call it was copied with, and is not counted inside, as before: \(q.heldLines)")
    }

    // MARK: A busy page scrolled, then still

    struct PageResult: CustomStringConvertible {
        var underHalf: Double?, clear: Double?, judgements: Int, coversPerLook: Double, callsPerLook: Double, ownPerLook: Double
        var heldAtStop: Int, largestHeld: Int
        var description: String {
            func s(_ x: Double?) -> String { x.map { String(format: "%.1f s", $0) } ?? "never" }
            return "under half \(s(underHalf)), clear \(s(clear)), \(judgements) judgements, \(String(format: "%.1f", coversPerLook)) covers and "
                + "\(String(format: "%.2f", callsPerLook)) calls a look (\(String(format: "%.2f", ownPerLook)) of one cover each), held at the stop \(heldAtStop)"
        }
    }

    /// A busy page in Safari under the Dock's display-sized window, opened, scrolled, then still. With `live` (the
    /// default), the live runs' page as their finder saw it (`UsableCoversTests.livePagePictures`: about 190 pictures a
    /// screen, every word a picture, every tenth borderline, about 1,100 judgements a round), at the virtual Mac's cost per
    /// judgement (`RuleJudge.vm`), scrolled 3 points a frame for 180 s as in the live runs; without it, the page these
    /// tests were first written with (`pagePictures`: 80 pictures and 32 lines of text a screen, every third picture
    /// borderline, about 270 judgements a round), scrolled 8 rows a frame for 60 s. The scrolling is real (the page's
    /// pixels move), so covers follow it and copies are made where content went.
    /// Measured from the stop: when the display is first under half covered and when nothing is drawn, the judgements spent,
    /// and per look the covers held, the calls made and those of step 3b that judged one cover on its own.
    static func busyPage(before: Bool, live: Bool = true) -> PageResult {
        let u = UsableCoversTests()
        var sim = u.pageSim(live: live)
        sim.p.rulesBeforeScrollCovers = before
        sim.p.rulesBeforeFlaggedOwnSize = before
        sim.full()
        _ = sim.settle(limit: 400)
        let open = sim.t
        sim.scroll(by: 0)
        // The live runs scrolled 3 points a frame for 180 s (`live`); the page these tests were written with, 8 for 60 s.
        let (step, seconds) = live ? (3, 180.0) : (8, 60.0)
        var dir = step
        while sim.t < open + seconds {
            if sim.offset + dir > 3000 - u.pageView.h || sim.offset + dir < 0 { dir = -dir }
            sim.scroll(by: dir)
        }
        let stop = sim.t, j0 = sim.judge.judgements, c0 = sim.judge.calls, heldAtStop = sim.p.held.count
        var looks = 0, covers = 0, own = 0, largest = 0
        var underHalf: Double?
        let runs0 = sim.p.runSerial
        var lastRun = runs0
        while sim.t < stop + 600 {
            sim.step()
            if sim.p.runSerial != lastRun {
                lastRun = sim.p.runSerial; looks += 1; covers += sim.p.held.count; largest = max(largest, sim.p.held.count)
                own += sim.p.lastRechecks.filter { $0.kind != .group }.count
            }
            if underHalf == nil && LiveReplay.share(sim.plans.last!.plan) < 0.5 { underHalf = sim.t - stop }
            if sim.drawsNothing(sim.plans.last!.plan) && !sim.p.needsAnotherLook { break }
        }
        let clear = sim.drawsNothing(sim.plans.last!.plan) ? sim.t - stop : nil
        let n = Double(max(1, looks))
        return PageResult(underHalf: underHalf, clear: clear, judgements: sim.judge.judgements - j0, coversPerLook: Double(covers) / n,
                          callsPerLook: Double(sim.judge.calls - c0) / n, ownPerLook: Double(own) / n, heldAtStop: heldAtStop, largestHeld: largest)
    }

    /// The busy page clears sooner after the scrolling stops with covers of scrolled content counted inside larger calls,
    /// with no more judgements. Optimised builds only: run with `swift test -c release -Xswiftc -enable-testing`.
    @Test(.enabled(if: !LiveReplayTests.unoptimised, "run with swift test -c release -Xswiftc -enable-testing"))
    func aScrolledBusyPageClearsSooner() {
        let before = Self.busyPage(before: true), after = Self.busyPage(before: false)
        print("busy page, rules before: \(before)")
        print("busy page, scrolled covers counted inside: \(after)")
        #expect(before.clear != nil && after.clear != nil, "both clear")
        #expect((after.clear ?? .infinity) <= (before.clear ?? .infinity), "no later")
        #expect(after.judgements <= before.judgements, "no more judgements")
    }
}

/// A judge whose calls all come back clean, and whose second clean checks (step 3c) come back as `background`.
final class SecondCheckJudge: Judging {
    var background: FrameVerdict?
    var backgroundCalls = 0
    func judgeArea(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int,
                   progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
        VerdictScript.clean(area)
    }
    func setRule(_ rule: DetectorRule) {}
    func checkAgainInBackground(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int) -> FrameVerdict? {
        guard let background else { return nil }
        backgroundCalls += 1
        return background
    }
}
