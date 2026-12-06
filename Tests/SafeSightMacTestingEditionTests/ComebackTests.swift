// SPDX-License-Identifier: Apache-2.0
// A stall ends the Testing edition and starts it again in place, at most three times in ten minutes; a run its owner
// quit never starts again; how the last run ended is said once. Nothing here runs a program: the start again is a
// stand-in that records the path and the arguments it was handed, and the notes go to a folder of their own.
import Foundation
import Testing
import SafeSightMacCore
@testable import SafeSightMacTestingEdition

/// What the end did, in order: "leave <t>", "start <path> <args...>", "end".
final class EndLog: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    private var argvs: [[String]] = []
    let ended = DispatchSemaphore(value: 0)
    func add(_ s: String) { lock.withLock { steps.append(s) }; if s == "end" { ended.signal() } }
    func started(_ path: UnsafeMutablePointer<CChar>, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        var args: [String] = []
        var i = 0
        while let p = argv[i] { args.append(String(cString: p)); i += 1 }
        lock.withLock { argvs.append(args); steps.append("start " + String(cString: path)) }
    }
    var all: [String] { lock.withLock { steps } }
    var starts: [[String]] { lock.withLock { argvs } }
}

@Suite struct ComebackTests {
    let exe = "/Applications/SafeSight Mac Testing.app/Contents/MacOS/safesight-mac"
    let t0 = 1_795_000_000

    func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("comeback-\(UUID().uuidString)") }

    /// A run as the app makes it at launch, with the end on the caller's thread and the backstop run by hand.
    func run(_ args: [String], in folder: URL, at now: Int, log: EndLog, pid: Int32 = 4242) -> RunEnding {
        RunEnding(arguments: args, executable: exe, folder: folder, pid: pid, now: Date(timeIntervalSince1970: TimeInterval(now)),
                  start: { log.started($0, $1) }, end: { log.add("end") }, clock: { now },
                  leave: { pen, t in pen?.leave(at: t); log.add("leave \(t)") }, startThread: { _ in })
    }

    @Test func theRuleCountsStartsInTheLastTenMinutes() {
        #expect(ComebackRule.limit == 3 && ComebackRule.window == 600)
        #expect(ComebackRule.allowed(earlier: [], now: t0))
        #expect(ComebackRule.allowed(earlier: [t0 - 10, t0 - 20], now: t0))
        #expect(!ComebackRule.allowed(earlier: [t0 - 10, t0 - 20, t0 - 30], now: t0))
        #expect(ComebackRule.allowed(earlier: [t0 - 10, t0 - 20, t0 - 600], now: t0), "ten minutes old: no longer counts")
        #expect(!ComebackRule.allowed(earlier: [t0 + 100, t0 + 50, t0 + 10], now: t0), "a clock set back never allows more")
    }

    @Test func theArgumentsAreReadBackOnlyWhenPlausible() {
        let f = ComebackRule.flag
        #expect(ComebackRule.times(in: [exe], now: t0).isEmpty, "a launch by its owner")
        #expect(ComebackRule.times(in: [exe, f, "\(t0)", "\(t0 - 5)"], now: t0) == [t0, t0 - 5])
        #expect(ComebackRule.times(in: [exe, f, "17950", "\(t0)"], now: t0).isEmpty, "cut off: nothing after it counts")
        #expect(ComebackRule.times(in: [exe, f, "\(t0 + 90_000)"], now: t0).isEmpty, "more than a day ahead")
        #expect(ComebackRule.times(in: [exe, f, "\(t0)", "\(t0)", "\(t0)", "\(t0)"], now: t0).count == ComebackRule.limit)
        #expect(ComebackRule.times(in: [exe, "-psn_0_1", f, "\(t0)"], now: t0) == [t0])
    }

    /// The watchdog's end leaves the note first, then starts the app's own executable again in place, with the time in
    /// its arguments; the new run reads it, says it started again, and is ready to do the same.
    @Test func aWatchdogEndStartsTheAppAgainInPlace() throws {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = run([exe], in: dir, at: t0, log: log)
        #expect(first.lastRun == nil)
        first.stalled()
        #expect(log.all == ["leave \(t0)", "start \(exe)", "end"], "the stand-in returns, so the end follows; execv never returns")
        let args = try #require(log.starts.first)
        #expect(args == [exe, ComebackRule.flag, "\(t0)"])
        let note = try String(contentsOf: dir.appendingPathComponent(StallNote.fileName), encoding: .utf8)
        #expect(note == "\(t0)\n")
        // The new program, in the same process: it says why it started, and its running note carries the time.
        let second = run(args, in: dir, at: t0 + 1, log: log)
        #expect(second.lastRun == .startedAgain(at: Date(timeIntervalSince1970: TimeInterval(t0)), times: 1))
        let running = try String(contentsOf: dir.appendingPathComponent(StallNote.runningFileName), encoding: .utf8)
        #expect(running == "running 4242 \(t0 + 1) after-stall \(t0)\n")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(StallNote.fileName).path) ||
                (try? Data(contentsOf: dir.appendingPathComponent(StallNote.fileName)))?.isEmpty == true, "the note was read and emptied")
    }

    /// A Mac on which the app stalls every time: it starts again three times in ten minutes, then stays ended, and the
    /// next launch by its owner says why.
    @Test func theLimitStopsTheLoop() throws {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        var args = [exe]
        var t = t0
        for k in 1...ComebackRule.limit {
            let r = run(args, in: dir, at: t, log: log)
            r.stalled()
            #expect(log.starts.count == k, "start again \(k)")
            args = log.starts[k - 1]
            t += 60
        }
        #expect(args == [exe, ComebackRule.flag, "\(t0 + 120)", "\(t0 + 60)", "\(t0)"])
        // The fourth stall, still within ten minutes of the first start again: no start again, the app ends.
        let fourth = run(args, in: dir, at: t, log: log)
        #expect(fourth.lastRun == .startedAgain(at: Date(timeIntervalSince1970: TimeInterval(t0 + 120)), times: 3))
        fourth.stalled()
        #expect(log.starts.count == ComebackRule.limit, "stayed ended")
        #expect(log.all.last == "end")
        // The owner opens it again: it says it stopped responding and stayed closed after three starts again.
        let next = run([exe], in: dir, at: t + 300, log: log)
        #expect(next.lastRun == .stayedClosed(at: Date(timeIntervalSince1970: TimeInterval(t)), times: 3))
        #expect(next.startedAgain.isEmpty, "a launch by its owner starts a fresh count")
        next.stalled()
        #expect(log.starts.count == ComebackRule.limit + 1, "and may start again after a stall")
        #expect(log.starts.last == [exe, ComebackRule.flag, "\(t + 300)"])
    }

    /// Ten minutes after the first of three starts again, a fourth is allowed, and only the starts still in the window
    /// travel on.
    @Test func startsOlderThanTenMinutesNoLongerCount() throws {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        let args = [exe, ComebackRule.flag, "\(t0 - 100)", "\(t0 - 200)", "\(t0 - 600)"]
        let r = run(args, in: dir, at: t0, log: log)
        r.stalled()
        #expect(log.starts == [[exe, ComebackRule.flag, "\(t0)", "\(t0 - 100)", "\(t0 - 200)"]])
    }

    /// Quit, ⌃⌥⌘Q and Remove stand it down first: a stall after that ends the app without starting it again, and a quit
    /// leaves nothing for the next launch to report.
    @Test func aRunItsOwnerQuitNeverStartsAgain() throws {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = run([exe], in: dir, at: t0, log: log)
        r.quitting()
        r.stalled()
        #expect(log.starts.isEmpty, "never started again")
        #expect(log.all.last == "end")
        // A plain quit, no stall: the next launch says nothing.
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        run([exe], in: dir2, at: t0, log: log).quitting()
        #expect(run([exe], in: dir2, at: t0 + 60, log: log).lastRun == nil)
        let running = try Data(contentsOf: dir2.appendingPathComponent(StallNote.runningFileName))
        #expect(!running.isEmpty, "the new run's own line")
    }

    /// A run that ended without being quit and without a stall (a crash, a signal): its running line is still there at
    /// the next launch, which says so once; the launch after that (once that run was quit) says nothing.
    @Test func aLeftoverRunningLineIsReportedOnce() {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = run([exe], in: dir, at: t0, log: log, pid: 111)              // ended some other way: nothing more happens
        let second = run([exe], in: dir, at: t0 + 3600, log: log, pid: 222)
        #expect(second.lastRun == .closedUnexpectedly(since: Date(timeIntervalSince1970: TimeInterval(t0))))
        second.quitting()
        #expect(run([exe], in: dir, at: t0 + 7200, log: log, pid: 333).lastRun == nil, "said once")
    }

    /// The stall note's write hangs (a stalled disk): the backstop finishes the end on its own, the app starts again,
    /// and the reason travels in its arguments, so the new run can say it although nothing reached the disk.
    @Test func aStalledNoteWriteStillLeavesAReadableReason() throws {
        let dir = folder(), log = EndLog(), stuck = DispatchSemaphore(value: 0), t0 = t0
        defer { try? FileManager.default.removeItem(at: dir); stuck.signal() }
        let r = RunEnding(arguments: [exe], executable: exe, folder: dir, pid: 4242, now: Date(timeIntervalSince1970: TimeInterval(t0)),
                          start: { log.started($0, $1) }, end: { log.add("end") }, clock: { t0 },
                          leave: { _, _ in stuck.wait() }, after: 0.05)
        Thread { r.stalled() }.start()
        #expect(log.ended.wait(timeout: .now() + 5) == .success, "ended although the note hung")
        let args = try #require(log.starts.first)
        #expect(log.starts.count == 1, "started again once")
        let next = run(args, in: dir, at: t0 + 1, log: EndLog())
        #expect(next.lastRun == .startedAgain(at: Date(timeIntervalSince1970: TimeInterval(t0)), times: 1))
        // Ended without starting again (past the limit) and with the note lost: the running note, written at launch,
        // still says the run did not end by a quit.
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        _ = run([exe], in: dir2, at: t0, log: EndLog())
        #expect(run([exe], in: dir2, at: t0 + 10, log: EndLog()).lastRun == .closedUnexpectedly(since: Date(timeIntervalSince1970: TimeInterval(t0))))
    }

    /// The end runs once, whichever of the end and the backstop gets there first.
    @Test func theEndRunsOnce() {
        final class Box: @unchecked Sendable { var block: (@Sendable () -> Void)? }
        let log = EndLog(), box = Box()
        let e = StallExit(leave: { log.add("leave") }, exit: { log.add("end") }, after: 0, startThread: { box.block = $0 })
        e.end()
        let b = box.block
        let t = Thread { b?() }
        t.start()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(log.all == ["leave", "end"])
    }

    /// The times are written into memory made at launch: every length, and the argument list ends with nil.
    @Test func theTimesAreWrittenWhole() {
        let log = EndLog()
        for now in [0, 7, 10, 1_795_000_000, Int(Int32.max), 99_999_999_999] {
            let c = Comeback(executable: exe, earlier: [], start: { log.started($0, $1) })
            c.fire(now: now)
            #expect(log.starts.last == [exe, ComebackRule.flag, "\(now)"])
        }
    }

    /// How the last run ended, in the menu and the report, in plain words.
    @Test func theLastRunIsSaidPlainly() {
        let at = Date(timeIntervalSince1970: 1_795_000_000)
        let f: (Date) -> String = { _ in "14:02" }
        #expect(LastRun.startedAgain(at: at, times: 1).menuText(f) ==
                "At 14:02, SafeSight Mac Testing stopped responding, so it started again by itself. Its covers were down for a moment while it did.")
        #expect(LastRun.stayedClosed(at: at, times: 3).menuText(f) ==
                "Last time, SafeSight Mac Testing stopped responding at 14:02. It had already started again by itself 3 times in 10 minutes, so it stayed closed, and its covers came down then.")
        #expect(LastRun.endedItself(at: at).menuText(f) == AppText.testingEndedItself(at: "14:02"))
        #expect(LastRun.closedUnexpectedly(since: at).menuText(f) ==
                "Last time, SafeSight Mac Testing closed without being quit. It had been running since 14:02, and its covers came down when it closed.")
        let iso = ISO8601DateFormatter().string(from: at)
        #expect(LastRun.startedAgain(at: at, times: 2).reportText == "stopped responding at \(iso) and started again by itself (2 in 10 minutes)")
        #expect(LastRun.closedUnexpectedly(since: at).reportText == "closed without being quit (running since \(iso))")
        for s in [AppText.testingStartedAgain(at: "12:00"), AppText.testingStayedClosed(at: "12:00", times: 3, minutes: 10),
                  AppText.testingClosedUnexpectedly(since: "12:00")] {
            #expect(AppText.testingAll.contains(s))
            for word in ["watch", "monitor", "detect", "caught", "track"] { #expect(!s.lowercased().contains(word), "\(s)") }
        }
    }

    /// The running note's line: written whole, read back, and an empty or broken one says nothing.
    @Test func theRunningLineRoundTrips() {
        let now = Date(timeIntervalSince1970: TimeInterval(t0 + 10))
        let r = StallNote.Running(pid: 42, since: t0, startedAgain: [t0 - 5, t0 - 50])
        #expect(r.line == "running 42 \(t0) after-stall \(t0 - 5) \(t0 - 50)\n")
        #expect(StallNote.Running.parse(r.line, now: now) == r)
        #expect(StallNote.Running.parse("running 42 \(t0)\n", now: now) == StallNote.Running(pid: 42, since: t0))
        for bad in ["", "\n", "running", "running 42", "running x \(t0)", "running 42 17950", "stopped 42 \(t0)"] {
            #expect(StallNote.Running.parse(bad, now: now) == nil, "\(bad)")
        }
    }
}
