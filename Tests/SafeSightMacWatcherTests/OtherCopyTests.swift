// SPDX-License-Identifier: Apache-2.0
// A copy of the Testing edition that took over from a stuck copy: the stuck copy's covers are on screen, and in what is
// captured, until it ends. Every display stays covered whole while it runs, however many clean frames are judged, and
// only a frame from a stream started after it ended lowers a cover. Fake display lists and plans; nothing is captured.
import CoreGraphics
import Testing
@testable import SafeSightMacWatcher

@Suite struct OtherCopyTests {
    let a = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 300, height: 200))
    let b = DisplayDescriptor(id: 2, bounds: CGRect(x: 300, y: 0, width: 300, height: 200))

    /// The other copy "alive" for 200 judged clean frames from fresh streams: every display covered whole throughout.
    /// Once it is gone, a frame from a stream started before that moment lowers nothing; one started after does.
    @Test func everyDisplayStaysWholeWhileTheOtherCopyRunsAndOnlyALaterFrameLowersACover() {
        let c = DisplayCoverage()
        c.reset(FakeDisplays.two.list)
        c.waitForOtherCopy()
        var alive = true
        var round = 0
        var last = 0
        while alive {
            last = c.generations.next()
            #expect(!c.accept(.clear(a), generation: last))
            #expect(!c.accept(.clear(b), generation: last))
            #expect(c.shown().allSatisfy { $0.wholeDisplay != nil }, "round \(round)")
            round += 1
            if round == 200 { alive = false }
        }
        #expect(c.waitingForOtherCopy)
        // A restart or Try again while it runs keeps the wait.
        c.reset(FakeDisplays.two.list)
        #expect(c.waitingForOtherCopy && !c.accept(.clear(a), generation: c.generations.next()))
        let from = c.otherCopyGone()
        #expect(!c.waitingForOtherCopy)
        #expect(from > last && from > c.generations.current)
        #expect(!c.accept(.clear(a), generation: last), "captured while it ran")
        #expect(!c.accept(.clear(a), generation: c.generations.current), "a stream started before it was gone")
        #expect(c.shown().allSatisfy { $0.wholeDisplay == .notYetJudged })
        let g = c.generations.next()
        #expect(g >= from)
        #expect(c.accept(.clear(a), generation: g))
        #expect(c.shownPlan(1)?.wholeDisplay == nil && c.shownPlan(2)?.wholeDisplay != nil, "each display by its own frame")
        #expect(c.accept(.clear(b), generation: g))
        #expect(c.shown().allSatisfy { $0.wholeDisplay == nil })
    }

    /// Plans accepted before the wait began are forgotten: the covers go back up whole, said as not yet judged (not the
    /// last fault's words), and only streams started from then on count.
    @Test func waitingCoversADisplayAlreadyJudged() {
        let c = DisplayCoverage()
        c.reset(FakeDisplays.two.list)
        let g = c.generations.next()
        #expect(c.accept(.clear(a), generation: g))
        c.fault(2, .noStream, generation: g)
        c.waitForOtherCopy()
        #expect(c.shown().allSatisfy { $0.wholeDisplay == .notYetJudged })
        #expect(c.required.values.allSatisfy { $0 > g }, "\(c.required)")
    }

    /// The judging side: nothing judged while it runs, nothing from a stream started before it ended, and what was
    /// judged before is forgotten exactly once, at the first frame admitted.
    @Test func theGateJudgesOnlyFramesFromAfterTheEnd() {
        var gate = OtherCopyGate()
        #expect(gate.admit(1) == (true, false), "no other copy: everything is judged")
        gate.wait()
        for g in 1...50 { #expect(gate.admit(g) == (false, false)) }
        gate.gone(from: 60)
        #expect(gate.admit(59) == (false, false))
        #expect(gate.admit(0) == (false, false))
        #expect(gate.admit(60) == (true, true), "the first: what was judged before goes")
        #expect(gate.admit(60) == (true, false))
        #expect(gate.admit(61) == (true, false))
        #expect(gate.admit(59) == (false, false), "a late frame from before still is not")
    }
}
