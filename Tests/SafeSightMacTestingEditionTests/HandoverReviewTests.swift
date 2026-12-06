// SPDX-License-Identifier: Apache-2.0
// The handover after a stall, where it could fail: a new copy that comes late, a ledger that cannot be written, a disk
// that hangs, a quit during the handover, and the new copy's side (Handover.NewCopy) with one display, several, one
// asleep, one joining, and none. Nothing here opens an app; the files go to a folder of their own.
import Darwin
import Foundation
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
    /// FIFO in its place blocks nothing (it reads as unreadable, so full).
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
        #expect(s.begin(now: 2000, allowed: true) == .limitReached)
    }

    /// A ledger that is there but cannot be opened (no permission), or is longer than a ledger ever is, counts as full:
    /// it is left as it is and nothing is asked for.
    @Test func aLedgerThatCannotBeOpenedOrIsTooLongCountsAsFull() throws {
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
            #expect(s.begin(now: 2000, allowed: true) == .limitReached, "\(kind)")
            chmod(url.path, 0o600)
            #expect(text(dir, Handover.ledgerName) == body, "\(kind): left as it is")
        }
    }

    /// This start cannot be written into the ledger at the stall (the write fails on the handle opened at launch): that
    /// counts as the limit, and nothing is asked for.
    @Test func aFailedLedgerWriteCountsAsTheLimit() throws {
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
        let readOnly = open("/dev/null", O_RDONLY)
        #expect(dup2(readOnly, found) == found)
        close(readOnly)
        #expect(s.begin(now: 2000, allowed: true) == .limitReached)
        #expect(opens.list.isEmpty)
        #expect(text(dir, Handover.fileName) == "limit 1 2000\n")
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
        #expect(steps.ended.wait(timeout: .now() + 3) == .success)
        let waited = Date().timeIntervalSince(began)
        #expect(waited >= 0.45 && waited < 1.5, "\(waited)")
        #expect(StallExit.hardCap < 10 && StallExit.hardCap > HandoverRule.callWait + HandoverRule.readyWait + StallExit.backstop - 0.1)
        // The quit key's own cap, with nothing else running: the earlier deadline wins.
        let quit = Steps2()
        let q = StallExit(leave: {}, exit: { quit.add("end") }, after: 30, cap: 30, startThread: { block in Thread.detachNewThread(block) })
        let at = Date()
        q.endWithin(30)
        q.endWithin(StallExit.quitCap)
        #expect(quit.ended.wait(timeout: .now() + 2) == .success)
        let took = Date().timeIntervalSince(at)
        #expect(took >= StallExit.quitCap - 0.05 && took < StallExit.quitCap + 0.5, "\(took)")
        // A later, longer deadline never puts off an earlier one.
        let again = Steps2()
        let r = StallExit(leave: {}, exit: { again.add("end") }, after: 30, cap: 30, startThread: { block in Thread.detachNewThread(block) })
        let from = Date()
        r.endWithin(StallExit.quitCap)
        r.endWithin(30)
        #expect(again.ended.wait(timeout: .now() + 2) == .success)
        #expect(Date().timeIntervalSince(from) < StallExit.quitCap + 0.5)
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
        #expect(steps.ended.wait(timeout: .now() + 4) == .success)
        let waited = Date().timeIntervalSince(began)
        #expect(waited >= 0.7 && waited < 2, "\(waited)")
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
        #expect(steps.ended.wait(timeout: .now() + 3) == .success)
        let waited = Date().timeIntervalSince(began)
        #expect(waited >= StallExit.quitCap - 0.05 && waited < StallExit.quitCap + 0.7, "\(waited)")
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
        #expect(c.awaitGo(timeout: 1) == .quit)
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
        #expect(steps.ended.wait(timeout: .now() + 2) == .success)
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
        #expect(Date().timeIntervalSince(began) < 2)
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
        #expect(steps.ended.wait(timeout: .now() + 1) == .success)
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
        var flushes = 0, quits = 0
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
                                    stuckAlive: { [unowned self] in self.alive }, quit: { [unowned self] in self.quits += 1 },
                                    onReady: { [unowned self] late, reads in self.ready.append((late, reads)) })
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
        r.later.run(until: 30)
        #expect(r.later.pending == 0, "nothing more is looked at after ready")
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
        #expect(r.copy.state == .over && r.later.pending == 0)
        #expect(r.copy.reads <= Int(Handover.NewCopy.watchFor / Handover.NewCopy.readyPoll) + 1)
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
        #expect(q.quits == 0 && q.copy.state == .over && q.later.pending == 0)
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
                                    after: { d, b in later.after(d, b) }, now: { later.now }, stuckAlive: { true }, quit: {},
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
                                     after: { d, b in later2.after(d, b) }, now: { later2.now }, stuckAlive: { true }, quit: {},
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
}
