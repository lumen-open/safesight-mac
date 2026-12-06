// SPDX-License-Identifier: Apache-2.0
// A stuck main thread under a cover ends the Testing edition; a main thread that answers, one with no cover up, or one
// held up with the whole process (a sleep, a paused virtual Mac, a debugger, a clock jump), never does.
import Foundation
import Testing
import SafeSightMacCore
@testable import SafeSightMacTestingEdition

@Suite struct StallWatchdogTests {
    let limit = StallWatchdog.limit

    @Test func itQuitsOnlyWhenACoverIsUpAndTheMainThreadIsSilent() {
        // Main thread silent for longer than the limit, a cover up: quit.
        #expect(StallWatchdog.shouldQuit(silence: limit + 0.1, coverShown: true))
        // No cover: nobody is stuck behind anything.
        #expect(!StallWatchdog.shouldQuit(silence: 100, coverShown: false))
        // Silent, but not yet for the limit.
        #expect(!StallWatchdog.shouldQuit(silence: limit - 0.5, coverShown: true))
    }

    @Test func silenceCountsOnlyTheWatchersOwnRunningTime() {
        var s = StallWatchdog.Silence(now: 0)
        // The first check has nothing to compare with.
        #expect(s.check(at: 0.5) == 0)
        // On time, no beat: the time since the last check counts in full.
        #expect(s.check(at: 1.5) == 1)
        #expect(s.check(at: 3.5) == 3)
        // Late (the Mac slept, App Nap, a debugger): one interval, not the gap.
        #expect(s.check(at: 90) == 4)
        // A beat since the last check starts again from it.
        s.beat(at: 90.4)
        #expect(abs(s.check(at: 91) - 0.6) < 1e-9)
        // A beat, then a late check: from the beat, but never more than one interval.
        s.beat(at: 92)
        #expect(s.check(at: 200) == 1)
        // A clock that went back counts nothing.
        #expect(s.check(at: 100) == 1)
        #expect(s.check(at: 101) == 2)
    }

    final class Clock: @unchecked Sendable {
        var now: TimeInterval = 1000
        let lock = NSLock()
        func read() -> TimeInterval { lock.withLock { now } }
        func advance(_ s: TimeInterval) { lock.withLock { now += s } }
    }

    /// The main queue, in the test's hands: questions wait until the test lets the main thread answer them.
    final class MainQueue: @unchecked Sendable {
        let lock = NSLock()
        var waiting: [@Sendable () -> Void] = []
        var asked = 0
        func ask(_ f: @escaping @Sendable () -> Void) { lock.withLock { waiting.append(f); asked += 1 } }
        /// The main thread is free: every waiting question is answered now.
        func answer() {
            let w = lock.withLock { () -> [@Sendable () -> Void] in defer { waiting = [] }; return waiting }
            w.forEach { $0() }
        }
        var pending: Int { lock.withLock { waiting.count } }
    }

    final class Activity: CoverActivity, @unchecked Sendable {
        let lock = NSLock()
        var held = false, begun = 0
        func begin() { lock.withLock { held = true; begun += 1 } }
        func end() { lock.withLock { held = false } }
    }

    final class Count: @unchecked Sendable {
        var n = 0
        let lock = NSLock()
        func add() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    struct Rig {
        let clock = Clock(), main = MainQueue(), quits = Count(), activity = Activity()
        let dog: StallWatchdog
        init(cover: Bool = true) {
            let clock = clock, main = main, quits = quits
            dog = StallWatchdog(clock: { clock.read() }, ask: { main.ask($0) }, activity: activity) { quits.add() }
            dog.setCoverShown(cover)
        }
        /// A healthy stretch: every second, a check; an idle main queue answers within milliseconds, so the last
        /// answer is about a second old when the next check comes. It ends just after a check, its question not yet
        /// answered: the worst moment for a sleep to begin.
        func healthy(seconds: Int) {
            for _ in 0..<seconds {
                clock.advance(0.01); main.answer()
                clock.advance(0.99); dog.check()
            }
        }
        /// The main thread blocked: checks go on every `every` seconds and nothing is answered. Returns the checks it
        /// took to end the app, or nil.
        func blocked(checks: Int, every: TimeInterval = 1) -> Int? {
            for i in 1...checks {
                clock.advance(every)
                if dog.check() { return i }
            }
            return nil
        }
    }

    @Test func aStuckMainThreadUnderACoverEndsTheAppAndAnAnsweringOneNever() {
        let r = Rig()
        r.healthy(seconds: 60)
        #expect(r.quits.value == 0)
        let took = r.blocked(checks: 12)
        #expect(took != nil && r.quits.value == 1, "ended within about \(Int(limit) + 1) seconds")
        #expect((took ?? 0) >= Int(limit), "not before the limit")
    }

    /// The quit key is watched off the main thread only while it has been silent a second or more with a cover up:
    /// never while it answers, never with no cover.
    @Test func silenceIsReportedOnlyAfterASecondWithACoverUp() {
        final class Seen: @unchecked Sendable {
            let lock = NSLock(); var all: [Bool] = []
            func add(_ b: Bool) { lock.withLock { all.append(b) } }
            var last: Bool? { lock.withLock { all.last } }
            var any: Bool { lock.withLock { all.contains(true) } }
            func clear() { lock.withLock { all = [] } }
        }
        let r = Rig(), seen = Seen()
        r.dog.onSilence = { seen.add($0) }
        r.healthy(seconds: 30)
        #expect(!seen.any, "an answering main thread is never silent")
        r.clock.advance(1); r.dog.check()
        #expect(seen.last == true, "silent past a second")
        r.main.answer()
        r.clock.advance(0.5); r.dog.check()
        #expect(seen.last == false, "it answered")
        seen.clear()
        r.dog.setCoverShown(false)
        _ = r.blocked(checks: 5)
        #expect(!seen.any, "no cover: never")
    }

    @Test func coversGoneMeansNoQuitEvenWhenStuck() {
        let r = Rig(cover: false)
        _ = r.blocked(checks: 30)
        #expect(r.quits.value == 0)
    }

    // A main-run-loop timer can be held back by macOS (App Nap, timer coalescing) while the main thread is fine. The
    // beat is the main queue's answer to each check, not a timer: no beat from anything else for a minute, every
    // question answered, and nothing ends.
    @Test func aHeldBackTimerIsNotAStall() {
        let r = Rig()
        r.healthy(seconds: 5)
        for _ in 0..<60 {
            r.clock.advance(0.01); r.main.answer()
            r.clock.advance(0.99); r.dog.check()
        }
        #expect(r.quits.value == 0)
    }

    // A main thread that is really blocked does not answer: it still ends, and only one question waits at a time.
    @Test func aBlockedMainThreadStillEndsAndQuestionsDoNotPileUp() {
        let r = Rig()
        r.healthy(seconds: 5)
        let asked = r.main.asked
        let took = r.blocked(checks: 20)
        #expect(took != nil)
        #expect(r.main.pending == 1)
        #expect(r.main.asked - asked <= 1)
    }

    // While a cover is up the activity that keeps App Nap off is held, once; it goes with the last cover and on stop.
    @Test func theActivityIsHeldOnlyWhileACoverIsUp() {
        let r = Rig(cover: false)
        #expect(!r.activity.held)
        r.dog.setCoverShown(true); r.dog.setCoverShown(true)
        #expect(r.activity.held && r.activity.begun == 1)
        r.dog.setCoverShown(false)
        #expect(!r.activity.held)
        r.dog.setCoverShown(true)
        r.dog.stop()
        #expect(!r.activity.held && r.activity.begun == 2)
        #expect(NoNapWhileCovered.options == .userInitiatedAllowingIdleSystemSleep)
        #expect(!NoNapWhileCovered.options.contains(.idleSystemSleepDisabled))
        #expect(!NoNapWhileCovered.options.contains(.idleDisplaySleepDisabled))
    }

    // The live run's exit: the virtual Mac was paused 81 s under a cover; at wake the watchdog's check ran first and
    // late, and the main thread was busy for a moment (displays, capture restarting) before it answered. The late
    // check was forgiven but the beat from before the gap stayed the last one, so the next check, on time, counted the
    // whole gap as silence and ended the app.
    @Test func aSleepThenABusyMainThreadAtWakeNeverEndsTheApp() {
        let r = Rig()
        r.healthy(seconds: 60)
        r.clock.advance(81)
        #expect(!r.dog.check())
        // The main thread is busy for 1.5 s, with one check on time.
        r.clock.advance(1); #expect(!r.dog.check(), "the sleep counted as main-thread silence")
        r.clock.advance(0.5); r.main.answer()
        r.clock.advance(0.5); #expect(!r.dog.check())
        r.healthy(seconds: 60)
        #expect(r.quits.value == 0)
    }

    // Every kind of hold-up the process can have: a short sleep, a long one, a paused virtual Mac (minutes), a debugger
    // (an hour). At worst the sleep begins just after a check, before its question is answered: the last answer is then
    // about a second old, and the late check adds one more, so a main thread busy for up to 6 s after wake keeps the
    // app running, and one blocked for 7 s ends it. (When the last question was answered before the sleep, the late
    // check counts from that answer, and the main thread has about 7 s.)
    @Test func noPauseOfAnyLengthEndsTheAppWhileTheMainThreadComesBackInTime() {
        for pause in [3.0, 9, 81, 600, 3600] {
            for busy in [0, 1, 3, 6, 7] {
                let r = Rig()
                r.healthy(seconds: 10)
                r.clock.advance(pause)
                r.dog.check()
                for _ in 0..<busy { r.clock.advance(1); r.dog.check() }
                r.main.answer()
                r.healthy(seconds: 20)
                #expect(r.quits.value == (busy >= 7 ? 1 : 0), "pause \(pause) s, busy \(busy) s")
            }
        }
    }

    // Several late checks in a row (the Mac dozing in and out, App Nap), the main thread answering in between: each
    // late check counts as one interval, never as the whole gap.
    @Test func repeatedLateChecksNeverAddUpToAStall() {
        let r = Rig()
        r.healthy(seconds: 10)
        for _ in 0..<5 {
            r.clock.advance(30); r.dog.check()
            r.clock.advance(0.4); r.main.answer()
        }
        r.healthy(seconds: 10)
        #expect(r.quits.value == 0)
    }

    // A monotonic clock never runs backwards, but if one ever did (or a wall clock were wired in by mistake and set
    // back), nothing is counted as silence and nothing ends.
    @Test func aClockThatJumpsBackwardsEndsNothing() {
        let r = Rig()
        r.healthy(seconds: 10)
        r.clock.advance(-3600)
        r.dog.check()
        r.clock.advance(1); r.dog.check()
        r.clock.advance(0.5); r.main.answer()
        r.healthy(seconds: 20)
        #expect(r.quits.value == 0)
    }

    // A real stall is still found after a sleep: the main thread never comes back after wake, and the app ends once
    // the main thread has been silent for the limit while the watchdog itself ran on time.
    @Test func aRealStallAfterWakeStillEndsTheApp() {
        let r = Rig()
        r.healthy(seconds: 10)
        r.clock.advance(81)
        r.dog.check()
        let took = r.blocked(checks: 30)
        #expect(r.quits.value == 1)
        #expect(took.map { $0 >= Int(limit) - 2 && $0 <= Int(limit) } == true, "ended \(took ?? -1) s after wake")
    }

    // A main thread that is stuck before the sleep and stays stuck after it: still ended, at most one interval of the
    // sleep counted.
    @Test func aStallThatSpansASleepStillEndsTheApp() {
        let r = Rig()
        r.healthy(seconds: 10)
        #expect(r.blocked(checks: 4) == nil)
        r.clock.advance(81); r.dog.check()
        let took = r.blocked(checks: 30)
        #expect(r.quits.value == 1)
        #expect((took ?? 99) <= Int(limit) - 4, "ended \(took ?? -1) s after wake")
    }

    // Every check late, and no answer at all: still ended, each late check counting one interval, so after about nine
    // of them (9 x the gap).
    @Test func aStallWhenEveryCheckRunsLateStillEnds() {
        for gap in [3.0, 10, 60] {
            let r = Rig()
            r.healthy(seconds: 10)
            let took = r.blocked(checks: 20, every: gap)
            #expect(took != nil && took! <= Int(limit) + 1, "gap \(gap) s: ended after \(took ?? -1) checks")
        }
    }

    // A stall on a Mac so loaded that every other check runs late: it still ends.
    @Test func aStallOnAMacWhereChecksRunLateStillEnds() {
        let r = Rig()
        r.healthy(seconds: 10)
        var checks = 0
        while r.quits.value == 0, checks < 40 {
            r.clock.advance(checks % 2 == 0 ? 1 : 4); r.dog.check(); checks += 1
        }
        #expect(r.quits.value == 1, "ended after \(checks) checks")
    }

    // The note the watchdog leaves: opened at launch, the seconds since 1970 written at the end, read once at the next
    // launch, then gone. A run that ended some other way leaves an empty file, which says nothing.
    @Test func theNoteSaysWhenItEndedItselfOnceAndHoldsNothingElse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stallnote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(StallNote.take(in: folder) == nil)
        let pen = try #require(StallNote.open(in: folder))
        #expect(StallNote.take(in: folder) == nil, "opened and never written: says nothing")
        let again = try #require(StallNote.open(in: folder))
        _ = pen
        again.leave(at: 1_795_000_000)
        let text = try String(contentsOf: folder.appendingPathComponent(StallNote.fileName), encoding: .utf8)
        #expect(text == "1795000000\n")
        #expect(StallNote.take(in: folder) == Date(timeIntervalSince1970: 1_795_000_000))
        #expect(StallNote.take(in: folder) == nil)
        #expect(StallNote.folder().lastPathComponent == AppText.productName)
    }

    // Only a plausible time is shown: a write cut off part-way, or a time far ahead, says nothing.
    @Test func aCutOffOrImplausibleNoteSaysNothing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("stallnote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date(timeIntervalSince1970: 1_795_000_000)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for text in ["17950", "1795000", "0", "-5", "abc", "1795200000"] {
            try Data((text + "\n").utf8).write(to: folder.appendingPathComponent(StallNote.fileName))
            #expect(StallNote.take(in: folder, now: now) == nil, "\(text)")
        }
        try Data("1794999000\n".utf8).write(to: folder.appendingPathComponent(StallNote.fileName))
        #expect(StallNote.take(in: folder, now: now) == Date(timeIntervalSince1970: 1_794_999_000))
    }

    final class Steps: @unchecked Sendable {
        let lock = NSLock()
        var steps: [String] = []
        let ended = DispatchSemaphore(value: 0)
        var threads = 0
        func add(_ s: String) { lock.withLock { steps.append(s) }; if s == "end" { ended.signal() } }
        var all: [String] { lock.withLock { steps } }
        func madeThread() { lock.withLock { threads += 1 } }
        var made: Int { lock.withLock { threads } }
    }

    // The backstop's and the cap's threads are made at launch; the end makes none. A note that never finishes being written does not
    // stop the end: the backstop, already waiting, ends the app after the default delay (two seconds; the covers stay up
    // meanwhile).
    @Test func theEndMakesNothingAndANoteThatHangsDoesNotStopIt() {
        #expect(StallExit.backstop == 2)
        let steps = Steps(), stuck = DispatchSemaphore(value: 0)
        let ending = StallExit(leave: { stuck.wait() }, exit: { steps.add("end") }, startThread: { block in
            steps.madeThread()
            let t = Thread(block: block); t.start()
        })
        #expect(steps.made == 2, "made at launch")
        // On a thread of its own, as on the watchdog's queue: a shared queue busy with other tests could start it late.
        Thread { ending.end() }.start()
        #expect(steps.ended.wait(timeout: .now() + 5) == .success, "ended although the note hung")
        #expect(steps.made == 2, "no thread made at the end")
        stuck.signal()
    }

    // In the usual case the note is left first, then the app ends at once, without waiting for the backstop.
    @Test func theNoteIsLeftBeforeTheEnd() {
        let steps = Steps()
        let ending = StallExit(leave: { steps.add("note") }, exit: { steps.add("end") }, after: 5)
        ending.end()
        #expect(steps.all == ["note", "end"])
    }
}
