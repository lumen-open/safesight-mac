// SPDX-License-Identifier: Apache-2.0
// The handover after a stall, where it could fail: a new copy that comes late, a ledger that cannot be written, a disk
// that hangs, a quit during the handover, and the new copy's side (Handover.NewCopy) with one display, several, one
// asleep, one joining, and none. Nothing here opens an app; the files go to a folder of their own.
import Darwin
import Foundation
import SafeSightMacCore
import Synchronization
import Testing
@testable import SafeSightMacTestingEdition

/// Runs blocks at simulated times, in order.
final class Later {
    var now: TimeInterval = 0
    private var due: [(at: TimeInterval, n: Int, block: () -> Void)] = []
    private var n = 0
    func after(_ d: TimeInterval, _ block: @escaping () -> Void) { n += 1; due.append((now + d, n, block)) }
    var pending: Int { due.count }
    func run(until t: TimeInterval) {
        while let next = due.filter({ $0.at <= t }).min(by: { ($0.at, $0.n) < ($1.at, $1.n) }) {
            due.removeAll { $0.n == next.n }
            now = next.at
            next.block()
        }
        now = t
    }
}

@Suite struct HandoverReviewTests {
    let boot = "TEST-BOOT"
    let t0 = 1_795_000_000

    func folder() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handover-review-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func text(_ dir: URL, _ name: String) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
    func put(_ dir: URL, _ name: String, _ s: String) throws {
        try Data(s.utf8).write(to: dir.appendingPathComponent(name))
    }

    // MARK: The limit: every start again counts, and the ledger fails closed

    /// The new copy comes after the stuck copy has ended (Launch Services slow): it launches as an ordinary copy and
    /// claims nothing. Every start again still counts, because the stuck copy wrote it before asking: eight stalls in a
    /// row ask for three new copies, then the app stays closed.
    @Test func aNewCopyThatComesLateStillCounts() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let opens = Steps2()
        var t = 10_000
        for k in 0..<8 {
            let r = RunEnding(folder: dir, pid: Int32(100 + k), now: Date(timeIntervalSince1970: TimeInterval(t0 + k * 30)),
                              claimed: 0, boot: boot, end: {}, clock: { 1_795_000_000 }, monotonic: { [t] in t },
                              leave: { pen, s in pen?.leave(at: s) }, open: { opens.add("open") }, after: 0.05, startThread: { _ in })
            r.stalled()
            r.processEnded()
            t += 30
        }
        #expect(opens.list.count == HandoverRule.limit)
        #expect(Handover.ledger(in: dir, boot: boot) == [10_000, 10_030, 10_060])
        #expect(text(dir, Handover.fileName).hasPrefix("limit 107 "))
    }

    /// A ledger that cannot be written (a folder in its place): nothing is asked for, ever. A ledger file made read-only:
    /// it is replaced whole at launch, so the count goes on and the limit holds. A ledger that does not read as one
    /// counts as full and is left as it is.
    @Test func aLedgerThatCannotBeWrittenAsksForNothing() throws {
        for kind in ["folder", "read-only", "garbage"] {
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent(Handover.ledgerName)
            switch kind {
            case "folder": try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            case "read-only": try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [])); chmod(url.path, 0o400)
            default: try put(dir, Handover.ledgerName, "boot \(boot)\n12x\n")
            }
            var asked = 0, taken = 0
            var pid: Int32 = 100
            for k in 0..<8 {
                let now = 2000 + k * 10
                let s = try #require(Handover.Sender(folder: dir, pid: pid, boot: boot, now: now))
                if s.begin(now: now, allowed: true) == .handingOver { asked += 1 }
                if Handover.Claim.take(in: dir, running: [pid], pid: pid + 1, now: now + 1, boot: boot) != nil { taken += 1 }
                pid += 1
            }
            #expect(asked == (kind == "read-only" ? HandoverRule.limit : 0), "\(kind): \(asked)")
            #expect(taken == asked, "\(kind)")
            if kind == "garbage" { #expect(text(dir, Handover.ledgerName) == "boot \(boot)\n12x\n", "left as it is") }
        }
    }

    /// The ledger is never emptied before it is written: launch writes it whole to a new file and moves that over it. A
    /// FIFO in its place blocks nothing (it reads as unreadable: nothing can be counted, so nothing is asked for).
    @Test func theLedgerIsReplacedWholeNeverEmptiedFirst() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [100, 1500, 1900]))
        _ = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000))
        #expect(text(dir, Handover.ledgerName) == "boot \(boot)\n1500\n1900\n", "what still counts, written whole")
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(Handover.ledgerName + ".new").path))
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: "OTHER", times: [1, 2, 3]))
        _ = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000))
        #expect(text(dir, Handover.ledgerName) == "boot \(boot)\n", "a new boot starts afresh")
        try FileManager.default.removeItem(at: dir.appendingPathComponent(Handover.ledgerName))
        #expect(mkfifo(dir.appendingPathComponent(Handover.ledgerName).path, 0o600) == 0)
        #expect(Handover.readLedger(in: dir, boot: boot) == .unreadable)
        let s = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000))
        #expect(s.begin(now: 2000, allowed: true) == .notCounted)
    }

    /// A ledger that is there but cannot be opened (no permission), or is longer than a ledger ever is: nothing can be
    /// counted, so it is left as it is, nothing is asked for, and the file says why (`nocount`, not `limit`).
    @Test func aLedgerThatCannotBeOpenedOrIsTooLongCountsNothing() throws {
        for kind in ["no permission", "too long"] {
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent(Handover.ledgerName)
            let body = kind == "too long" ? RestartLedger.text(boot: boot, times: Array(repeating: 1000, count: 1000))
                                          : RestartLedger.text(boot: boot, times: [1990])
            try put(dir, Handover.ledgerName, body)
            if kind == "no permission" { chmod(url.path, 0) }
            defer { chmod(url.path, 0o600) }
            #expect(Handover.readLedger(in: dir, boot: boot) == .unreadable, "\(kind)")
            let s = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000))
            #expect(s.begin(now: 2000, allowed: true) == .notCounted, "\(kind)")
            #expect(text(dir, Handover.fileName) == "nocount 1 2000\n", "\(kind)")
            chmod(url.path, 0o600)
            #expect(text(dir, Handover.ledgerName) == body, "\(kind): left as it is")
        }
    }

    /// This start cannot be written into the ledger at the stall (the write fails on the handle opened at launch):
    /// nothing is asked for, and the file says it could not be counted.
    @Test func aFailedLedgerWriteAsksForNothing() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let opens = Steps2()
        let s = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000, open: { opens.add("open") }))
        // The ledger's handle, found by its path, is swapped for one that cannot be written.
        let ledgerPath = dir.appendingPathComponent(Handover.ledgerName).resolvingSymlinksInPath().path
        var found: Int32 = -1
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for fd in Int32(3)..<Int32(4096) where fcntl(fd, F_GETPATH, &buf) == 0 {
            let path = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            if URL(fileURLWithPath: path).resolvingSymlinksInPath().path == ledgerPath,
               fcntl(fd, F_GETFL) & O_ACCMODE == O_WRONLY { found = fd; break }
        }
        try #require(found >= 0)
        // The same file, opened read-only: still the ledger at the path, but a write to it fails.
        let readOnly = open(ledgerPath, O_RDONLY)
        #expect(dup2(readOnly, found) == found)
        close(readOnly)
        #expect(s.begin(now: 2000, allowed: true) == .notCounted)
        #expect(opens.list.isEmpty)
        #expect(text(dir, Handover.fileName) == "nocount 1 2000\n")
        #expect(Handover.ledger(in: dir, boot: boot).isEmpty, "nothing counted")
    }

    /// A later launch moved a new ledger over the one this copy opened at launch (or it was removed): the entry would
    /// land in a file nobody reads, so it is not written there, and nothing is asked for.
    @Test func aLedgerReplacedSinceLaunchIsNotWrittenIntoBlind() throws {
        for kind in ["replaced", "removed"] {
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let opens = Steps2()
            let s = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000, open: { opens.add("open") }))
            let url = dir.appendingPathComponent(Handover.ledgerName)
            if kind == "replaced" {
                try put(dir, Handover.ledgerName + ".other", RestartLedger.text(boot: boot, times: [1990]))
                #expect(rename(dir.appendingPathComponent(Handover.ledgerName + ".other").path, url.path) == 0)
            } else {
                try FileManager.default.removeItem(at: url)
            }
            #expect(s.begin(now: 2000, allowed: true) == .notCounted, "\(kind)")
            #expect(opens.list.isEmpty, "\(kind)")
            #expect(text(dir, Handover.fileName) == "nocount 1 2000\n", "\(kind)")
            if kind == "replaced" { #expect(Handover.ledger(in: dir, boot: boot) == [1990], "the ledger at the path, untouched") }
        }
        // The same ledger, still there: counted.
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try #require(Handover.Sender(folder: dir, pid: 1, boot: boot, now: 2000, open: {}))
        #expect(s.begin(now: 2000, allowed: true) == .handingOver)
        #expect(Handover.ledger(in: dir, boot: boot) == [2000])
    }

    @Test func theLedgerIsReadStrictly() {
        #expect(RestartLedger.contents("", boot: "A") == .none)
        #expect(RestartLedger.contents("boot A\n", boot: "A") == .times([]))
        #expect(RestartLedger.contents("boot A\n5\n6", boot: "A") == .times([5, 6]), "an append cut short still counts")
        #expect(RestartLedger.contents("boot B\n5\n", boot: "A") == .none)
        #expect(RestartLedger.contents("boot A\n5\n\n6\n", boot: "A") == .unreadable)
        #expect(RestartLedger.contents("boot A\n-5\n", boot: "A") == .unreadable)
        #expect(RestartLedger.contents("5\n6\n", boot: "A") == .unreadable)
        #expect(RestartLedger.contents("boot \n", boot: "A") == .unreadable)
    }

    // MARK: Ending on time, whatever the disk does

    /// The note's write and the backstop's wait both hang: the cap's thread, which does no I/O, ends the app on time.
    @Test func theHardCapEndsTheAppWhenEverythingHangs() {
        let steps = Steps2(), stuck = DispatchSemaphore(value: 0)
        defer { stuck.signal(); stuck.signal() }
        let e = StallExit(leave: { stuck.wait() }, exit: { steps.add("end") }, after: 30, cap: 0.5,
                          handover: nil, awaitEnd: { _ in stuck.wait() })
        let began = Date()
        Thread.detachNewThread { e.end() }
        #expect(steps.ended.wait(timeout: .now() + 20) == .success)
        let waited = Date().timeIntervalSince(began)
        // Upper bounds here only tell the cap from a hang (the stand-ins never return): wide, as CI can stall for seconds.
        #expect(waited >= 0.45 && waited < 10, "\(waited)")
        #expect(StallExit.hardCap < 10 && StallExit.hardCap > HandoverRule.callWait + HandoverRule.readyWait + StallExit.backstop - 0.1)
        // The quit key's own cap, with nothing else running: the earlier deadline wins.
        let quit = Steps2()
        let q = StallExit(leave: {}, exit: { quit.add("end") }, after: 30, cap: 30, startThread: { block in Thread.detachNewThread(block) })
        let at = Date()
        q.endWithin(30)
        q.endWithin(StallExit.quitCap)
        #expect(quit.ended.wait(timeout: .now() + 20) == .success)
        let took = Date().timeIntervalSince(at)
        #expect(took >= StallExit.quitCap - 0.05 && took < 10, "the 0.3 s deadline, not the 30 s one: \(took)")
        // A later, longer deadline never puts off an earlier one.
        let again = Steps2()
        let r = StallExit(leave: {}, exit: { again.add("end") }, after: 30, cap: 30, startThread: { block in Thread.detachNewThread(block) })
        let from = Date()
        r.endWithin(StallExit.quitCap)
        r.endWithin(30)
        #expect(again.ended.wait(timeout: .now() + 20) == .success)
        #expect(Date().timeIntervalSince(from) < 10, "well before the 30 s one")
    }

    /// A stall whose handover file is a full FIFO, so the stuck copy's handover line never gets written: the app still
    /// ends at the cap.
    @Test func aStallWhoseWritesHangStillEnds() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(Handover.fileName).path
        #expect(mkfifo(path, 0o600) == 0)
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: { steps.add("end") }, monotonic: { 100 },
                          open: { steps.add("open") }, after: 30, cap: 0.8)
        let filler = open(path, O_WRONLY | O_NONBLOCK)
        var chunk = [UInt8](repeating: 0x41, count: 1024)
        while write(filler, &chunk, chunk.count) > 0 {}
        let began = Date()
        Thread.detachNewThread { r.stalled() }
        #expect(steps.ended.wait(timeout: .now() + 20) == .success)
        let waited = Date().timeIntervalSince(began)
        #expect(waited >= 0.7 && waited < 10, "the 0.8 s cap, not the 30 s backstop: \(waited)")
        #expect(!steps.list.contains("open"), "the write never returned")
        let drain = open(path, O_RDONLY | O_NONBLOCK)
        while read(drain, &chunk, chunk.count) > 0 {}
        close(drain); close(filler)
        r.processEnded()
    }

    /// ⌃⌥⌘Q just after the stall note was left and before the handover began: the note is emptied all the same (the
    /// owner chose this end), and nothing is asked for.
    @Test func theQuitKeyBetweenTheNoteAndTheHandoverEmptiesTheNote() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        final class Box: @unchecked Sendable { var r: RunEnding? }
        let box = Box()
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: { steps.add("end") }, clock: { 1_795_000_000 },
                          monotonic: { 5000 }, leave: { pen, t in pen?.leave(at: t); box.r?.quitKey() },
                          open: { steps.add("open") }, startThread: { _ in })
        box.r = r
        r.stalled()
        #expect(steps.list == ["end"])
        #expect(text(dir, StallNote.fileName).isEmpty)
        box.r = nil
        r.processEnded()
    }

    /// ⌃⌥⌘Q during a stall whose `quit` line cannot be written (the handover file a full FIFO): the app ends within
    /// `quitCap` all the same, by the cap alone (the backstop's thread is left out here).
    @Test func theQuitKeyEndsTheAppEvenIfItsWritesHang() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent(Handover.fileName).path
        #expect(mkfifo(path, 0o600) == 0)
        let steps = Steps2()
        let first = Atomic(true)
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: { steps.add("end") }, monotonic: { 100 }, open: {},
                          after: 30, cap: 30, startThread: { block in
                              if first.exchange(false, ordering: .relaxed) { Thread.detachNewThread(block) }   // the cap's only
                          })
        r.stalled()                                         // the handover line goes in; the call returns at once
        let filler = open(path, O_WRONLY | O_NONBLOCK)
        var chunk = [UInt8](repeating: 0x41, count: 1024)
        while write(filler, &chunk, chunk.count) > 0 {}
        let began = Date()
        Thread.detachNewThread { r.quitKey() }
        #expect(steps.ended.wait(timeout: .now() + 20) == .success)
        let waited = Date().timeIntervalSince(began)
        #expect(waited >= StallExit.quitCap - 0.05 && waited < 10, "the quit cap, not the 30 s one: \(waited)")
        let drain = open(path, O_RDONLY | O_NONBLOCK)
        while read(drain, &chunk, chunk.count) > 0 {}
        close(drain); close(filler)
        r.processEnded()
    }

    // MARK: A quit during the handover

    /// The stuck copy's main thread comes back during the handover and its owner quits from the menu: a `quit` line,
    /// so the new copy ends; the running note, which the new copy took over, is not emptied by the stuck copy; the stall
    /// note is.
    @Test func aMenuQuitDuringTheHandoverStandsTheNewCopyDown() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot, end: {},
                          clock: { 1_795_000_000 }, monotonic: { 5000 }, open: {}, startThread: { _ in })
        r.stalled()
        let c = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 5001, boot: boot))
        let notes = StallNote.atLaunch(cameBack: 1, pid: 43, in: dir, now: Date(timeIntervalSince1970: TimeInterval(t0 + 2)))
        #expect(notes.mark != nil)
        r.quitting()
        #expect(c.quitAsked)
        #expect(text(dir, StallNote.runningFileName) == "running 43 \(t0 + 2) came-back 1\n", "the new copy's note, left to it")
        #expect(text(dir, StallNote.fileName).isEmpty)
        notes.mark?.close()
        r.processEnded()
    }

    /// The same with no new copy yet: the stuck copy empties its own running note, and no copy can claim afterwards.
    @Test func aMenuQuitBeforeAnyClaimEmptiesTheNoteAndAllowsNone() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot, end: {},
                          clock: { 1_795_000_000 }, monotonic: { 5000 }, open: {}, startThread: { _ in })
        r.stalled()
        r.quitting()
        #expect(text(dir, StallNote.runningFileName).isEmpty)
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 5001, boot: boot) == nil)
        r.processEnded()
        let next = RunEnding(folder: dir, pid: 44, boot: boot, end: {}, open: {}, startThread: { _ in })
        #expect(next.lastRun == nil)
        next.processEnded()
    }

    /// A terminate signal during the handover (the stuck copy's main thread still stuck): a `quit` line, so the new copy
    /// that claimed ends, and the app ends.
    @Test func aTerminateSignalDuringTheHandoverStandsTheNewCopyDown() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { 5000 }, open: { steps.add("open") },
                          startThread: { _ in })
        r.stalled()
        let c = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 5001, boot: boot))
        r.terminated()
        #expect(steps.list == ["open", "end"])
        #expect(c.quitAsked)
        #expect(c.awaitGo(timeout: 10) == .quit)
        r.processEnded()
    }

    /// A terminate signal before any stall: the app ends, and a stall after it (as if the end were slow) asks for no new
    /// copy. Who sent it is not known: the notes are kept, so the next launch says the run ended without being quit.
    @Test func aTerminateSignalBeforeAStallEndsTheAppWithNoNewCopy() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { 5000 }, open: { steps.add("open") },
                          startThread: { _ in })
        r.terminated()
        r.stalled()
        #expect(!steps.list.contains("open"))
        #expect(steps.list.first == "end")
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 5001, boot: boot) == nil)
        #expect(text(dir, StallNote.runningFileName).hasPrefix("running 42 "))
        r.processEnded()
        let next = RunEnding(folder: dir, pid: 44, boot: boot, end: {}, open: {}, startThread: { _ in })
        #expect(next.lastRun != nil)
        next.processEnded()
    }

    /// The watch itself: a SIGTERM to this process runs the action on the watch's queue, and does not end the process.
    @Test func aTerminateSignalIsSeenOffTheMainThread() {
        let steps = Steps2()
        let w = TerminateWatch { steps.add("end") }
        #expect(raise(SIGTERM) == 0)
        #expect(steps.ended.wait(timeout: .now() + 10) == .success)
        withExtendedLifetime(w) {}
    }

    /// The running note's lock is let go only when a new copy is really asked for: at the limit it is kept.
    @Test func theRunningNoteIsLetGoOnlyWhenHandingOver() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [4800, 4900, 4950]))
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: {}, monotonic: { 5000 }, open: {}, startThread: { _ in })
        r.stalled()
        #expect(text(dir, Handover.fileName).hasPrefix("limit "))
        #expect(StallNote.atLaunch(pid: 43, in: dir).mark == nil, "still held")
        r.processEnded()
    }

    /// A copy that took over but found the stuck copy already gone at `ready` says it did not keep the covers up.
    @Test func aCopyThatTookOverLateSaysSo() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, StallNote.fileName, "\(t0)\n")
        let r = RunEnding(folder: dir, pid: 43, now: Date(timeIntervalSince1970: TimeInterval(t0 + 2)), claimed: 1, boot: boot,
                          end: {}, open: {}, startThread: { _ in })
        #expect(r.lastRun == .cameBack(at: Date(timeIntervalSince1970: TimeInterval(t0)), times: 1))
        r.cameBackLate()
        #expect(r.lastRun == .endedItself(at: Date(timeIntervalSince1970: TimeInterval(t0)), since: nil, tried: true))
        let words = r.lastRun!.menuText { _ in "14:02" }
        #expect(!words.contains("couldn't") && !words.contains("stayed up"))
        r.processEnded()
    }

    /// The handover file's lock: a claim tries for a bounded time, then gives up.
    @Test func aClaimGivesUpOnALockHeldElsewhere() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.fileName, "handover 42 1000\n")
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [1000]))
        let holder = open(dir.appendingPathComponent(Handover.fileName).path, O_RDONLY)
        #expect(flock(holder, LOCK_EX) == 0)
        let began = Date()
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 50, now: 1001, boot: boot) == nil)
        #expect(Date().timeIntervalSince(began) < 10, "it gave up rather than waiting for the lock")
        flock(holder, LOCK_UN); close(holder)
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 50, now: 1001, boot: boot) != nil)
    }

    /// The quit key's timer is made at launch, suspended; a silence resumes it, an answer suspends it again.
    @Test func theQuitKeyTimerOnlyRunsDuringASilence() {
        let steps = Steps2()
        let down = Atomic(true)
        let w = QuitKeyWatch(pressed: { _ in down.load(ordering: .relaxed) }, action: { steps.add("end") })
        #expect(!w.watching)
        #expect(steps.ended.wait(timeout: .now() + 0.3) == .timedOut, "suspended: nothing read")
        w.mainThreadSilent(true)
        w.mainThreadSilent(true)                            // twice: still one resume
        #expect(steps.ended.wait(timeout: .now() + 10) == .success)
        w.mainThreadSilent(false)
        #expect(!w.watching)
        w.mainThreadSilent(false)
    }

    // MARK: The new copy's side

    final class Rig {
        let later = Later()
        var listed: [UInt32] = [1]
        var shown = true
        var alive = true
        var flushes = 0, quits = 0, aliveAsks = 0, gone = 0, lingers = 0, gaveUp = 0
        var ready: [(Bool, Int)] = []
        var copy: Handover.NewCopy!
        let dir: URL
        let claim: Handover.Claim

        init(dir: URL, boot: String) throws {
            self.dir = dir
            try Data("handover 42 1000\n".utf8).write(to: dir.appendingPathComponent(Handover.fileName))
            try Data(RestartLedger.text(boot: boot, times: [1000]).utf8).write(to: dir.appendingPathComponent(Handover.ledgerName))
            claim = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 1001, boot: boot))
            copy = Handover.NewCopy(claim: claim, listed: { [unowned self] in self.listed }, shown: { [unowned self] in self.shown },
                                    flush: { [unowned self] in self.flushes += 1 },
                                    after: { [unowned self] d, b in self.later.after(d, b) }, now: { [unowned self] in self.later.now },
                                    stuckAlive: { [unowned self] in self.aliveAsks += 1; return self.alive },
                                    quit: { [unowned self] in self.quits += 1 },
                                    onReady: { [unowned self] late, reads in self.ready.append((late, reads)) },
                                    onStuckGone: { [unowned self] in self.gone += 1 },
                                    onStuckLingers: { [unowned self] in self.lingers += 1 },
                                    onGaveUp: { [unowned self] in self.gaveUp += 1 })
            copy.start()
        }
        var file: String { (try? String(contentsOf: dir.appendingPathComponent(Handover.fileName), encoding: .utf8)) ?? "" }
        var readyWritten: Bool { file.contains("ready 43\n") }
        func quitAsked() {
            let fd = open(dir.appendingPathComponent(Handover.fileName).path, O_WRONLY | O_APPEND)
            _ = Array("quit\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
            close(fd)
        }
    }

    @Test func theNewCopySaysReadyOnlyOnceItsCanvasesAreSeen() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.copy.drawn(whole: [])
        r.later.run(until: 1)
        #expect(!r.readyWritten && r.flushes == 0, "nothing covered whole yet")
        r.copy.drawn(whole: [1])
        #expect(r.flushes == 1)
        r.later.run(until: 2)
        #expect(r.readyWritten && r.copy.state == .ready)
        #expect(r.ready.count == 1 && r.ready[0].0 == false && r.ready[0].1 == 1, "\(r.ready)")
        let reads = r.copy.reads
        r.later.run(until: 5)
        #expect(r.gone == 0 && r.copy.reads == reads, "the window list is not read after ready; the stuck copy still runs")
        r.alive = false
        r.later.run(until: 30)
        #expect(r.gone == 1 && r.gaveUp == 0 && r.lingers == 0)
        #expect(r.later.pending == 0, "nothing more is looked at after ready and the stuck copy's end")
    }

    /// Two displays: not ready while one is covered; one asleep (not listed as active): ready with the other.
    @Test func theNewCopyWaitsForEveryListedDisplay() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.listed = [1, 2]
        r.copy.drawn(whole: [1])
        r.later.run(until: 1)
        #expect(!r.readyWritten)
        r.copy.drawn(whole: [1, 2])
        r.later.run(until: 2)
        #expect(r.readyWritten)
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let q = try Rig(dir: dir2, boot: boot)
        q.listed = [1]                                      // display 2 asleep: out of the active list
        q.copy.drawn(whole: [1])
        q.later.run(until: 1)
        #expect(q.readyWritten)
    }

    /// A display joins while the window list is read: its canvas is not seen, so no `ready` from that round; the next
    /// drawing that covers it whole, and its canvas seen, is.
    @Test func aDisplayJoiningMidHandoverIsWaitedFor() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.copy.drawn(whole: [1])
        r.listed = [1, 3]; r.shown = false                  // joined before the first read
        r.later.run(until: 3)
        #expect(!r.readyWritten, "never seen over display 3: nothing said")
        #expect(r.copy.state == .waiting)
        r.shown = true
        r.copy.drawn(whole: [1, 3])
        r.later.run(until: 4)
        #expect(r.readyWritten)
    }

    /// The window list never shows the canvases: `ready` is never written (the stuck copy's own wait ends it), and the
    /// reading stops after `watchFor`.
    @Test func theNewCopyNeverSaysReadyUnseen() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.shown = false
        r.copy.drawn(whole: [1])
        r.later.run(until: 60)
        #expect(!r.readyWritten && r.ready.isEmpty)
        #expect(r.copy.state == .over && r.gaveUp == 1, "it says it gave up, once")
        #expect(r.copy.reads <= Int(Handover.NewCopy.watchFor / Handover.NewCopy.readyPoll) + 1)
        // The stuck copy is still looked at (its end lets the covers be judged again), and nothing else is.
        #expect(r.later.pending == 1 && r.gone == 0)
        r.alive = false
        r.later.run(until: 62)
        #expect(r.gone == 1 && r.later.pending == 0 && r.gaveUp == 1)
    }

    /// The canvases show in the window list only after 2 s, with no new drawing: the reading goes on from the last
    /// drawing, and `ready` follows once they are seen.
    @Test func canvasesSeenLateStillMakeReady() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.shown = false
        r.copy.drawn(whole: [1])
        r.later.run(until: 2)
        #expect(!r.readyWritten)
        r.shown = true
        r.later.run(until: 3.5)
        #expect(r.readyWritten)
    }

    /// No display listed: never ready; a quit during the stall is still seen (here at 3 s), and this copy ends.
    @Test func withNoDisplayListedAQuitIsStillSeen() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.listed = []
        r.copy.drawn(whole: [])
        r.later.run(until: 3)
        r.quitAsked()
        r.later.run(until: 3.2)
        #expect(r.quits == 1 && !r.readyWritten)
        // Without a quit: the looking stops after `watchFor`.
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let q = try Rig(dir: dir2, boot: boot)
        q.listed = []
        q.later.run(until: 60)
        #expect(q.quits == 0 && q.copy.state == .over && q.gaveUp == 1)
        q.alive = false
        q.later.run(until: 62)
        #expect(q.later.pending == 0 && q.gone == 1)
    }

    /// A quit while the window list is read: no `ready`, this copy ends.
    @Test func aQuitWhileConfirmingEndsTheNewCopy() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.shown = false
        r.copy.drawn(whole: [1])
        r.later.run(until: 0.5)
        r.quitAsked()
        r.later.run(until: 0.535)                           // the next read of the window list, before the 0.1 s watch
        #expect(r.quits == 1 && !r.readyWritten && r.copy.state == .over)
        // Between the canvases being seen and `ready`: no `ready`.
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let q = try Rig(dir: dir2, boot: boot)
        q.copy.drawn(whole: [1])
        q.later.run(until: 0.03)                            // seen at 0.02; `ready` due at 0.07
        q.quitAsked()
        q.later.run(until: 1)
        #expect(q.quits == 1 && !q.readyWritten && q.copy.state == .over && q.ready.isEmpty)
        #expect(q.later.pending == 0 && q.gone == 0 && q.gaveUp == 0, "a quit ends the looking, the stuck copy's too")
    }

    /// Right after `ready`, ⌃⌥⌘Q is asked for again every 0.05 s until it is this copy's (here the stuck copy lets it go
    /// 0.08 s after `ready`), then no more; and for 3 s at most if it never is.
    @Test func theQuitKeyIsAskedForAgainRightAfterReady() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let later = Later()
        var asked: [TimeInterval] = []
        var freeAt = TimeInterval.infinity
        var readyAt: TimeInterval?
        try Data("handover 42 1000\n".utf8).write(to: dir.appendingPathComponent(Handover.fileName))
        try Data(RestartLedger.text(boot: boot, times: [1000]).utf8).write(to: dir.appendingPathComponent(Handover.ledgerName))
        let claim = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 1001, boot: boot))
        let copy = Handover.NewCopy(claim: claim, listed: { [1] }, shown: { true }, flush: {},
                                    after: { d, b in later.after(d, b) }, now: { later.now }, stuckAlive: { later.now < 0.5 }, quit: {},
                                    onReady: { _, _ in readyAt = later.now; freeAt = later.now + 0.08 },
                                    shortcut: { asked.append(later.now); return later.now >= freeAt })
        copy.start()
        copy.drawn(whole: [1])
        later.run(until: 1)
        let ready = try #require(readyAt)
        #expect(asked.first.map { abs($0 - ready) < 0.001 } == true, "asked at once: \(asked)")
        #expect(asked.count == 3, "\(asked)")             // at ready, +0.05, +0.10: free from +0.08
        #expect((asked.last ?? 0) - ready < 0.11)
        later.run(until: 30)
        #expect(asked.count == 3 && later.pending == 0)
        // Never free: asked for 3 s, then left to the app's own retry every 2 s.
        let dir2 = folder()
        defer { try? FileManager.default.removeItem(at: dir2) }
        let later2 = Later()
        var tries = 0
        try Data("handover 42 1000\n".utf8).write(to: dir2.appendingPathComponent(Handover.fileName))
        try Data(RestartLedger.text(boot: boot, times: [1000]).utf8).write(to: dir2.appendingPathComponent(Handover.ledgerName))
        let claim2 = try #require(Handover.Claim.take(in: dir2, running: [42], pid: 43, now: 1001, boot: boot))
        let copy2 = Handover.NewCopy(claim: claim2, listed: { [1] }, shown: { true }, flush: {},
                                     after: { d, b in later2.after(d, b) }, now: { later2.now }, stuckAlive: { later2.now < 0.5 }, quit: {},
                                     onReady: { _, _ in }, shortcut: { tries += 1; return false })
        copy2.start()
        copy2.drawn(whole: [1])
        later2.run(until: 30)
        #expect(tries >= 55 && tries <= 63, "\(tries)")
        #expect(later2.pending == 0)
    }

    /// The stuck copy had already ended when the canvases were seen: `ready` all the same, and it says it was late.
    @Test func aLateReadySaysSo() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.alive = false
        r.copy.drawn(whole: [1])
        r.later.run(until: 1)
        #expect(r.readyWritten && r.ready.first?.0 == true)
    }

    /// The stuck copy's end is seen within a poll, said once, and nothing more is looked at for it.
    @Test func theStuckCopysEndIsSeenWithinAPoll() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.copy.drawn(whole: [1])
        r.later.run(until: 3)
        #expect(r.readyWritten && r.gone == 0 && !r.copy.stuckGone)
        r.alive = false
        r.later.run(until: 3 + Handover.NewCopy.stuckPoll + 0.001)
        #expect(r.gone == 1 && r.copy.stuckGone)
        let asks = r.aliveAsks
        r.later.run(until: 40)
        #expect(r.gone == 1 && r.aliveAsks == asks && r.later.pending == 0)
    }

    /// A stuck copy still running `stuckLingers` after the answer (it ends by the hard cap, so it never should): said
    /// once, then looked at every second, never given up on; its end is still seen.
    @Test func aStuckCopyThatLingersIsSaidOnceAndStillWatched() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = try Rig(dir: dir, boot: boot)
        r.copy.drawn(whole: [1])
        r.later.run(until: Handover.NewCopy.stuckLingers - 0.1)
        #expect(r.lingers == 0 && r.gone == 0)
        r.later.run(until: Handover.NewCopy.stuckLingers + 0.1)
        #expect(r.lingers == 1)
        let asks = r.aliveAsks
        r.later.run(until: Handover.NewCopy.stuckLingers + 10.05)
        #expect(r.aliveAsks - asks >= 9 && r.aliveAsks - asks <= 11, "every second: \(r.aliveAsks - asks)")
        r.later.run(until: 300)
        #expect(r.lingers == 1 && r.gone == 0 && r.later.pending == 1, "still looked at")
        r.alive = false
        r.later.run(until: 302)
        #expect(r.gone == 1 && r.later.pending == 0)
    }

    // MARK: A quit never ends the app from the backstop

    /// Once the owner quit, the backstop answers nothing and does not return, past every handover deadline, until
    /// `afterQuit` (beyond the hard cap): ending the app is the quitting path's, after it has emptied the notes. A `quit`
    /// line seen without the flag is answered with nothing either, and the handover's own deadlines still end the wait.
    @Test func aQuitNeverEndsTheAppFromTheBackstop() throws {
        #expect(Handover.Sender.afterQuit > StallExit.hardCap)
        for how in ["flag", "line"] {
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let woke: UInt64 = 1_000_000_000
            let clock = Atomic<UInt64>(woke)
            let s = try #require(Handover.Sender(folder: dir, pid: 42, boot: boot, now: 1000, open: {},
                                                 clockNanos: { clock.load(ordering: .sequentiallyConsistent) }))
            #expect(s.begin(now: 1000, allowed: true) == .handingOver)
            _ = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 1001, boot: boot))
            if how == "flag" { s.quit() } else {
                let fd = open(dir.appendingPathComponent(Handover.fileName).path, O_WRONLY | O_APPEND)
                _ = Array("quit\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
                close(fd)
            }
            let done = Steps2()
            Thread.detachNewThread { s.awaitEnd(woke: woke, noteWait: 2, poll: 1_000); done.add("end") }
            #expect(done.ended.wait(timeout: .now() + 0.3) == .timedOut, "\(how): waits")
            #expect(!text(dir, Handover.fileName).contains("\ngo "), "\(how): answers nothing")
            let deadlines = HandoverRule.readyWait + 0.5
            clock.store(woke + UInt64(deadlines * 1e9), ordering: .sequentiallyConsistent)
            if how == "flag" {
                #expect(done.ended.wait(timeout: .now() + 0.3) == .timedOut, "flag: past the handover's deadlines, still waiting")
                clock.store(woke + UInt64((Handover.Sender.afterQuit + 0.01) * 1e9), ordering: .sequentiallyConsistent)
            }
            #expect(done.ended.wait(timeout: .now() + 10) == .success, "\(how)")
            #expect(!text(dir, Handover.fileName).contains("\ngo "), "\(how)")
        }
    }

    /// The ordering, with real threads: after a quit during a stall, the notes are emptied before the stall's side
    /// ends the app (the 9.5 s cap aside, which ends it whatever is under way). The menu's quit: the stall's side does
    /// not end the app within the test's half second (the app ends itself next). The quit key: the end comes after the
    /// notes are emptied.
    @Test func theNotesAreEmptiedBeforeAQuitCanEndTheApp() throws {
        for how in ["menu", "key"] {
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            final class Seen: @unchecked Sendable {
                let lock = NSLock(); var at: [String] = []; let ended = DispatchSemaphore(value: 0)
            }
            let seen = Seen()
            let stall = dir.appendingPathComponent(StallNote.fileName), running = dir.appendingPathComponent(StallNote.runningFileName)
            let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                              end: {
                                  let a = (try? String(contentsOf: stall, encoding: .utf8)) ?? ""
                                  let b = (try? String(contentsOf: running, encoding: .utf8)) ?? ""
                                  seen.lock.withLock { seen.at.append(a + "|" + b) }
                                  seen.ended.signal()
                              },
                              clock: { 1_795_000_000 }, monotonic: { 5000 }, open: {}, cap: 30)
            r.stalled()
            #expect(!text(dir, StallNote.fileName).isEmpty, "\(how): the stall note is there")
            if how == "menu" {
                r.quitting()
                #expect(seen.ended.wait(timeout: .now() + 0.5) == .timedOut, "menu: the stall's side ends nothing")
                #expect(text(dir, StallNote.fileName).isEmpty && text(dir, StallNote.runningFileName).isEmpty)
            } else {
                Thread.detachNewThread { r.quitKey() }
                #expect(seen.ended.wait(timeout: .now() + 10) == .success)
                #expect(seen.lock.withLock { seen.at } == ["|"], "key: both notes empty when it ended")
            }
            r.processEnded()
        }
    }

    /// A launch that cannot take over while the running copy is ending after a stall says so (open it again in a few
    /// seconds), not that it is already running; an older copy's lines, or none, do not count.
    @Test func aLaunchDuringAnotherCopysEndSaysItIsClosing() {
        #expect(Handover.otherCopyIsEnding([.handover(pid: 42, at: 1)], running: [42]))
        #expect(Handover.otherCopyIsEnding([.limit(pid: 42, at: 1)], running: [42]))
        #expect(Handover.otherCopyIsEnding([.nocount(pid: 42, at: 1)], running: [42]))
        #expect(!Handover.otherCopyIsEnding([.handover(pid: 41, at: 1)], running: [42]), "not the running copy's")
        #expect(!Handover.otherCopyIsEnding([], running: [42]))
        #expect(!Handover.otherCopyIsEnding([.ready(pid: 42)], running: [42]))
        #expect(AppText.testingOtherCopyEnding != AppText.testingAlreadyRunning)
    }

    // MARK: Whether the stuck copy is still there

    /// Its pid gone but one of its windows still on screen (the window server takes them off a little later): still
    /// there. An unreadable window list: still there. Gone only once no window of its pid is on screen and the kernel
    /// no longer knows the pid, or the pid now belongs to a process that started at another time or to another app.
    @Test func theStuckCopyCountsAsThereWhileAWindowOfItsIsOnScreen() {
        let own = "org.example.safesightmac.testing"
        func look(_ k: Handover.StuckLook.Kernel, listed: Bool = true, id: String? = own, start: Int64? = 500,
                  windows: [Int32]? = [7, 9]) -> Handover.StuckLook {
            Handover.StuckLook(kernel: k, listed: listed, bundleID: id, startTime: start, windowOwners: windows)
        }
        func there(_ l: Handover.StuckLook, startedAt: Int64? = 500) -> Bool {
            Handover.stuckCopyStillThere(42, l, ownBundleID: own, startedAt: startedAt)
        }
        // A window of its own on screen keeps it there, whatever else is said.
        #expect(there(look(.gone, listed: false, id: nil, start: nil, windows: [7, 42])))
        #expect(there(look(.known, id: "com.example.other", windows: [42])))
        #expect(there(look(.known, start: 900, windows: [42])))
        #expect(there(look(.gone, windows: nil)), "the window list unreadable")
        // No window of its: the process decides.
        #expect(!there(look(.gone)))
        #expect(there(look(.known)))
        #expect(there(look(.known, id: nil)), "no identifier: still there")
        #expect(there(look(.known, listed: false, id: nil)))
        #expect(!there(look(.known, id: "com.example.other")), "another app's identifier")
        #expect(there(look(.known, id: own)), "the same identifier, wherever the bundle is")
        #expect(!there(look(.known, start: 900)), "started at another time: another process")
        #expect(there(look(.known, start: nil)), "start time unknown now")
        #expect(there(look(.known, start: 900), startedAt: nil), "start time unknown at the claim")
        #expect(there(look(.unsure)))
        #expect(!there(look(.unsure, listed: false)))
        #expect(there(look(.known, windows: [])))
        #expect(!there(look(.gone, windows: [])))
    }

    /// The owner quits while the stuck copy writes its `handover` line: no new copy is asked for, the running note's
    /// lock is kept, a `quit` line follows, and `begin` says it stood down (so the stall's side leaves the end to the
    /// quitting path).
    @Test func aQuitWhileTheHandoverLineIsWrittenAsksForNothing() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        final class Box: @unchecked Sendable { var s: Handover.Sender? }
        let box = Box(), opens = Steps2()
        let s = try #require(Handover.Sender(folder: dir, pid: 42, boot: boot, now: 1000, open: { opens.add("open") },
                                             clockNanos: { _ = box.s?.standDown(); return 1 }))
        box.s = s
        var released = false
        #expect(s.begin(now: 1000, allowed: true, handingOver: { released = true }) == .stoodDown)
        box.s = nil
        #expect(opens.list.isEmpty && !released)
        let file = text(dir, Handover.fileName)
        #expect(file.hasPrefix("handover 42 1000\n") && file.hasSuffix("quit\n"), "\(file)")
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 1001, boot: boot) == nil, "nothing to claim")
        #expect(Handover.ledger(in: dir, boot: boot) == [1000], "the start still counts")
    }
}
