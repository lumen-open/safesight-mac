// SPDX-License-Identifier: Apache-2.0
// How a run of the Testing edition ends, and how the next launch says how the last one did: the running note written at
// launch and emptied at a quit, the stall note, and the end with its backstop. The notes go to a folder of their own; the
// end is a stand-in.
import Foundation
import Testing
import SafeSightMacCore
@testable import SafeSightMacTestingEdition

/// What the end did, in order: "leave <t>", "end".
final class EndLog: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    let ended = DispatchSemaphore(value: 0)
    func add(_ s: String) { lock.withLock { steps.append(s) }; if s == "end" { ended.signal() } }
    var all: [String] { lock.withLock { steps } }
}

@Suite struct RunEndingTests {
    let t0 = 1_795_000_000

    func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("run-ending-\(UUID().uuidString)") }
    func date(_ t: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(t)) }

    /// A run as the app makes it at launch, with the end on the caller's thread and no backstop thread.
    func run(in folder: URL, at now: Int, log: EndLog, pid: Int32 = 4242) -> RunEnding {
        // No new copy is asked for here (the session counts as ending): these tests are about the notes (HandoverTests).
        RunEnding(folder: folder, pid: pid, now: date(now), sessionEnding: { true }, end: { log.add("end") }, clock: { now },
                  leave: { pen, t in pen?.leave(at: t); log.add("leave \(t)") }, open: {}, startThread: { _ in })
    }

    /// A stall: the note is left, then the app ends. The next launch says it ended itself, with when that run started.
    @Test func aStallLeavesTheTimeAndTheNextLaunchSaysSo() {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = run(in: dir, at: t0, log: log)
        first.stalled()
        first.processEnded()
        #expect(log.all == ["leave \(t0 + 0)", "end"])
        let next = run(in: dir, at: t0 + 60, log: EndLog())
        #expect(next.lastRun == .endedItself(at: date(t0), since: date(t0), tried: false))
    }

    /// A run quit by its owner leaves nothing to say; the new run's own line is written.
    @Test func aRunItsOwnerQuitIsNotReported() throws {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = run(in: dir, at: t0, log: log)
        first.quitting(); first.processEnded()
        #expect(run(in: dir, at: t0 + 60, log: log).lastRun == nil)
        let running = try Data(contentsOf: dir.appendingPathComponent(StallNote.runningFileName))
        #expect(String(decoding: running, as: UTF8.self) == "running 4242 \(t0 + 60)\n", "the new run's own line")
    }

    /// A run that ended without being quit and without a stall (a crash, a signal): its running line is still there at
    /// the next launch, which says so once; the launch after that (once that run was quit) says nothing.
    @Test func aLeftoverRunningLineIsReportedOnce() {
        let dir = folder(), log = EndLog()
        defer { try? FileManager.default.removeItem(at: dir) }
        run(in: dir, at: t0, log: log, pid: 111).processEnded()   // ended some other way: nothing more happens
        let second = run(in: dir, at: t0 + 3600, log: log, pid: 222)
        #expect(second.lastRun == .closedUnexpectedly(since: date(t0), cameBack: 0))
        second.quitting(); second.processEnded()
        #expect(run(in: dir, at: t0 + 7200, log: log, pid: 333).lastRun == nil, "said once")
    }

    /// The stall note's write hangs (a stalled disk): the backstop ends the app on its own, and the running note, written
    /// at launch, still tells the next launch the run did not end by a quit.
    @Test func aStalledNoteWriteStillLeavesAReadableReason() {
        let dir = folder(), log = EndLog(), stuck = DispatchSemaphore(value: 0), t0 = t0
        defer { try? FileManager.default.removeItem(at: dir); stuck.signal() }
        let r = RunEnding(folder: dir, pid: 4242, now: date(t0), sessionEnding: { true }, end: { log.add("end") }, clock: { t0 },
                          leave: { _, _ in stuck.wait() }, open: {}, after: 0.05)
        Thread { r.stalled() }.start()
        #expect(log.ended.wait(timeout: .now() + 5) == .success, "ended although the note hung")
        r.processEnded()
        #expect(run(in: dir, at: t0 + 10, log: EndLog()).lastRun == .closedUnexpectedly(since: date(t0), cameBack: 0))
    }

    /// Both notes are read before either is written again: a launch never empties the last run's evidence unread.
    @Test func theLastRunsNotesAreReadBeforeAnyIsWritten() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("\(t0 + 5)\n".utf8).write(to: dir.appendingPathComponent(StallNote.fileName))
        try Data("running 77 \(t0)\n".utf8).write(to: dir.appendingPathComponent(StallNote.runningFileName))
        let notes = StallNote.atLaunch(pid: 88, in: dir, now: date(t0 + 60))
        #expect(notes.last == .endedItself(at: date(t0 + 5), since: date(t0), tried: false))
        #expect(try Data(contentsOf: dir.appendingPathComponent(StallNote.fileName)).isEmpty, "opened empty for this run")
        #expect(String(decoding: try Data(contentsOf: dir.appendingPathComponent(StallNote.runningFileName)), as: UTF8.self)
                == "running 88 \(t0 + 60)\n")
    }

    /// Two launches racing: the second cannot take the running note's lock while the first runs, so it reads nothing as
    /// its own last run and writes over nothing; once the first has ended, the next launch reads its line.
    @Test func aRacingSecondLaunchNeitherReportsNorDestroysTheNotes() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("\(t0 + 5)\n".utf8).write(to: dir.appendingPathComponent(StallNote.fileName))
        try Data("running 77 \(t0)\n".utf8).write(to: dir.appendingPathComponent(StallNote.runningFileName))
        let first = run(in: dir, at: t0 + 60, log: EndLog(), pid: 88)
        #expect(first.lastRun == .endedItself(at: date(t0 + 5), since: date(t0), tried: false))
        let racer = run(in: dir, at: t0 + 61, log: EndLog(), pid: 99)
        #expect(racer.lastRun == nil, "the first run's notes are not the racer's to report")
        #expect(String(decoding: try Data(contentsOf: dir.appendingPathComponent(StallNote.runningFileName)), as: UTF8.self)
                == "running 88 \(t0 + 60)\n", "and it wrote over nothing")
        racer.processEnded(); first.processEnded()
        #expect(run(in: dir, at: t0 + 120, log: EndLog(), pid: 100).lastRun == .closedUnexpectedly(since: date(t0 + 60), cameBack: 0))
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

    /// How the last run ended, in the menu and the report, in plain words.
    @Test func theLastRunIsSaidPlainly() {
        let at = date(t0)
        let f: (Date) -> String = { _ in "14:02" }
        #expect(LastRun.endedItself(at: at, since: nil, tried: false).menuText(f) == AppText.testingEndedItself(at: "14:02"))
        #expect(LastRun.closedUnexpectedly(since: at, cameBack: 0).menuText(f) ==
                "Last time, SafeSight Mac Testing closed without being quit. It had been running since 14:02, and its covers came down when it closed.")
        let iso = ISO8601DateFormatter().string(from: at), iso2 = ISO8601DateFormatter().string(from: date(t0 - 600))
        #expect(LastRun.endedItself(at: at, since: nil, tried: false).reportText == "ended itself at \(iso) after it stopped responding")
        #expect(LastRun.endedItself(at: at, since: date(t0 - 600), tried: false).reportText ==
                "ended itself at \(iso) after it stopped responding (running since \(iso2))")
        #expect(LastRun.closedUnexpectedly(since: at, cameBack: 0).reportText == "closed without being quit (running since \(iso))")
        let s = AppText.testingClosedUnexpectedly(since: "12:00")
        #expect(AppText.testingAll.contains(s))
        for word in ["watch", "monitor", "detect", "caught", "track"] { #expect(!s.lowercased().contains(word), "\(s)") }
    }

    /// The running note's line: written whole, read back, and an empty or broken one says nothing. Words a later build
    /// adds after the start time do not stop it being read.
    @Test func theRunningLineRoundTrips() {
        let now = date(t0 + 10)
        let r = StallNote.Running(pid: 42, since: t0)
        #expect(r.line == "running 42 \(t0)\n")
        #expect(StallNote.Running.parse(r.line, now: now) == r)
        #expect(StallNote.Running.parse("running 42 \(t0) more words\n", now: now) == r)
        for bad in ["", "\n", "running", "running 42", "running x \(t0)", "running 42 17950", "stopped 42 \(t0)", "running 0 \(t0)"] {
            #expect(StallNote.Running.parse(bad, now: now) == nil, "\(bad)")
        }
    }
}
