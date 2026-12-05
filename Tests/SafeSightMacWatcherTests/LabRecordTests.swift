// SPDX-License-Identifier: Apache-2.0
// What step 3b records about its calls and the held covers for the lab event log (`RecheckCall`'s area, entries and
// round fill; `DisplayPipeline.heldStates`): consistent with the calls and covers it describes. Synthetic rectangles only.
import CoreGraphics
import Foundation
import Preprocess
import Testing
@testable import DetectorCore
@testable import SafeSightMacWatcher

@Suite struct LabRecordTests {
    /// `UsableCoversTests`' busy page, scrolled for 10 s, then still until it settles, then a cover with no call of its
    /// window's to be judged by: every call of step 3b says where it was and what it judged, and every held cover is listed
    /// as it stands.
    @Test func everyRecheckAndHeldCoverIsRecordedAsItIs() {
        let u = UsableCoversTests()
        var sim = u.pageSim()
        sim.full()
        _ = sim.settle(limit: 400)
        let open = sim.t
        sim.scroll(by: 0)
        var dir = 8
        while sim.t < open + 10 {
            if sim.offset + dir > 3000 - u.pageView.h || sim.offset + dir < 0 { dir = -dir }
            sim.scroll(by: dir)
        }
        var groups = 0, own = 0, voted = 0, last = sim.p.runSerial, problems: [String] = []
        func check(_ sim: ScreenSim) {
            for c in sim.p.lastRechecks {
                if c.kind == .group { groups += 1 } else { own += 1 }
                if c.voted { voted += 1 }
                if c.area == nil { problems.append("no area: \(c)") }
                if c.entriesOver > c.entries || c.fill > c.fillOf || c.fillOf > c.entries { problems.append("counts: \(c)") }
                if c.voted && c.fill != c.fillOf { problems.append("voted with the round not full: \(c)") }
                if c.short && c.spent != 0 { problems.append("short but spent: \(c)") }
                if c.earlier + c.unjudged > c.entriesOver { problems.append("earlier and unjudged: \(c)") }
                if c.short && c.nextCost <= c.budget { problems.append("short with the next entry affordable: \(c)") }
                if c.kind != .group && c.members != 1 { problems.append("own call of \(c.members) covers") }
            }
            let states = sim.p.heldStates(now: sim.t)
            if states.count != sim.p.held.count { problems.append("\(states.count) states for \(sim.p.held.count) covers") }
            for (s, h) in zip(states, sim.p.held) where s.clean != h.clean || s.round != h.round.count || s.rect != h.lastGlobal {
                problems.append("state \(s) for \(h.rel)")
            }
        }
        func look(_ sim: inout ScreenSim) -> Bool {
            sim.step()
            guard sim.p.runSerial != last else { return false }
            last = sim.p.runSerial
            check(sim)
            return true
        }
        let stop = sim.t
        while sim.t < stop + 300 {
            if look(&sim), sim.drawsNothing(sim.plans.last!.plan) && !sim.p.needsAnotherLook { break }
        }
        // Then a cover made by no call that can be made again, over the page: judged by a call of its own.
        sim.p.held.append(DisplayPipeline.Held(target: .window(number: 40, ownerPID: 860), rel: CGRect(x: 100, y: 200, width: 200, height: 150),
                                               whole: false, kind: .plain, clean: 0))
        let added = sim.t
        while sim.t < added + 120 && !sim.p.held.isEmpty { _ = look(&sim) }
        #expect(groups > 0 && own > 0 && voted > 0, "group calls \(groups), own calls \(own), votes \(voted)")
        #expect(problems.isEmpty, "\(problems.count) problems, e.g. \(problems.prefix(3))")
    }

    /// A held cover's marks say what it is: a cover for entries left unjudged has "o" and a call ("c"); one whose window
    /// left the list has "g".
    @Test func aHeldCoversMarksSayWhatItIs() {
        let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300))
        let p = DisplayPipeline(display: d, judger: VerdictScript { VerdictScript.clean($0) }, budgetShare: 1e6, ignoredPIDs: [], callWallMs: .infinity)
        var h = DisplayPipeline.Held(target: .window(number: 7, ownerPID: 70), rel: CGRect(x: 10, y: 10, width: 50, height: 40), whole: false,
                                     kind: .plain, clean: 2, fromOverload: true, call: CGRect(x: 0, y: 0, width: 100, height: 100))
        h.lastGlobal = CGRect(x: 110, y: 60, width: 50, height: 40)
        h.missingSince = 5
        h.stillSince = 3
        p.held = [h]
        let s = p.heldStates(now: 10)
        #expect(s.count == 1)
        #expect(s.first?.marks == "goc" && s.first?.window == 7 && s.first?.kind == "plain" && s.first?.clean == 2 && s.first?.stillFor == 7)
        #expect(s.first?.rect == CGRect(x: 110, y: 60, width: 50, height: 40))
    }
}
