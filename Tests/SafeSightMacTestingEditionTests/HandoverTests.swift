// SPDX-License-Identifier: Apache-2.0
// The handover after a stall: a stuck copy asks for a new copy and keeps its covers up until the new copy is ready; the
// limit is kept on disk; a forged handover file starts nothing; the quit key and the end of the session stop it. Nothing
// here opens an app: "a new copy" is a stand-in that claims the handover from another thread, and the files go to a
// folder of their own.
import CoreGraphics
import Darwin
import Foundation
import notify
import Synchronization
import Testing
import SafeSightMacCore
@testable import SafeSightMacTestingEdition

/// Steps recorded from several threads.
final class Steps2: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    let ended = DispatchSemaphore(value: 0)
    func add(_ s: String) { lock.withLock { all.append(s) }; if s == "end" { ended.signal() } }
    var list: [String] { lock.withLock { all } }
}

@Suite struct HandoverTests {
    let boot = "TEST-BOOT"
    let t0 = 1_795_000_000

    /// A fresh folder, made (the app's folder is made at launch, before the handover file is opened).
    func folder() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("handover-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func text(_ dir: URL, _ name: String) -> String {
        (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }
    func put(_ dir: URL, _ name: String, _ s: String) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(s.utf8).write(to: dir.appendingPathComponent(name))
    }

    // MARK: 1. The restart ledger

    @Test func theLedgerBelongsToOneBootAndCountsTheWindow() {
        #expect(RestartLedger.times("boot A\n100\n200\n", boot: "A") == [100, 200])
        #expect(RestartLedger.times("boot A\n100\n", boot: "B") == [], "a new boot clears it")
        #expect(RestartLedger.times("", boot: "A") == [])
        #expect(RestartLedger.times(RestartLedger.text(boot: "A", times: [5, 6]), boot: "A") == [5, 6])
        #expect(HandoverRule.recent([100, 500, 700], now: 1000) == [500, 700])
        #expect(HandoverRule.allowed([500, 700], now: 1000))
        #expect(!HandoverRule.allowed([500, 600, 700], now: 1000), "the fourth in ten minutes is not")
        #expect(HandoverRule.allowed([300, 600, 700], now: 1000), "one older than ten minutes no longer counts")
        // Times ahead of now (a ledger from elsewhere, or written by hand) count: nothing can make room by the clock.
        #expect(!HandoverRule.allowed([5000, 6000, 7000], now: 1000))
        #expect(!Monotonic.bootID().isEmpty)
    }

    /// The limit does not use the wall clock: setting the date back or forward changes nothing (`Monotonic`).
    @Test func theLimitHoldsWhenTheClockIsChanged() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [1000, 1100, 1200]))
        let steps = Steps2()
        // Wall clock a year back, then a year ahead: the stuck copy still sees three starts in the window.
        for wall in [t0 - 31_536_000, t0 + 31_536_000] {
            let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(wall)), boot: boot,
                              end: { steps.add("end") }, clock: { wall }, monotonic: { 1300 },
                              leave: { pen, t in pen?.leave(at: t) }, open: { steps.add("open") }, after: 0.05,
                              startThread: { _ in })
            r.stalled()
            #expect(!steps.list.contains("open"))
            #expect(text(dir, Handover.fileName) == "limit 42 1300\n")
            r.processEnded()
        }
    }

    // MARK: 2. The stuck copy's end

    @Test func underTheLimitItWritesTheHandoverAndAsksForANewCopy() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [900]))
        let s = try #require(Handover.Sender(folder: dir, pid: 77, boot: boot, now: 990, open: { steps.add("open") }))
        #expect(s.begin(now: 1000, allowed: true, handingOver: { steps.add("release") }) == .handingOver)
        #expect(steps.list == ["release", "open"])
        #expect(text(dir, Handover.fileName) == "handover 77 1000\n")
        #expect(text(dir, Handover.ledgerName) == "boot \(boot)\n900\n1000\n", "its own start counted before it asked")
        #expect(s.begin(now: 1010, allowed: true) == .notAllowed, "once only")
        // The next copy's stall starts the file afresh.
        let t = try #require(Handover.Sender(folder: dir, pid: 78, boot: boot, now: 1005, open: { steps.add("open") }))
        #expect(t.begin(now: 1010, allowed: true) == .handingOver)
        #expect(text(dir, Handover.fileName) == "handover 78 1010\n")
    }

    @Test func atTheLimitItSaysSoAndAsksForNothing() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [700, 800, 900]))
        let s = try #require(Handover.Sender(folder: dir, pid: 77, boot: boot, now: 950, open: { steps.add("open") }))
        #expect(s.begin(now: 1000, allowed: true, handingOver: { steps.add("release") }) == .limitReached)
        #expect(steps.list.isEmpty, "nothing asked for, and the running note's lock kept")
        #expect(text(dir, Handover.fileName) == "limit 77 1000\n")
        #expect(Handover.ledger(in: dir, boot: boot) == [700, 800, 900], "nothing more counted")
    }

    @Test func notAllowedItWritesNothing() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let s = try #require(Handover.Sender(folder: dir, pid: 77, boot: boot, now: 1000, open: { steps.add("open") }))
        #expect(s.begin(now: 1000, allowed: false) == .notAllowed)
        #expect(steps.list.isEmpty && text(dir, Handover.fileName).isEmpty)
        #expect(Handover.ledger(in: dir, boot: boot).isEmpty, "nothing counted")
        // After the quit key, nothing is begun even if asked: the sender itself remembers.
        let q = try #require(Handover.Sender(folder: dir, pid: 78, boot: boot, now: 1000, open: { steps.add("open") }))
        q.quit()
        #expect(text(dir, Handover.fileName) == "quit\n")
        #expect(q.begin(now: 1000, allowed: true) == .notAllowed)
        #expect(steps.list.isEmpty && text(dir, Handover.fileName).isEmpty, "emptied: no copy was asked for, none needs it")
        #expect(Handover.ledger(in: dir, boot: boot).isEmpty, "nothing counted")
        // A file left by an older stall is emptied all the same, so the next launch is not told how that one went.
        try put(dir, Handover.fileName, "handover 5 900\nclaim 6 0123456789abcdef\nready 6\n")
        let o = try #require(Handover.Sender(folder: dir, pid: 79, boot: boot, now: 1000, open: { steps.add("open") }))
        #expect(o.begin(now: 1000, allowed: false) == .notAllowed)
        #expect(text(dir, Handover.fileName).isEmpty)
        #expect(Handover.leftover(in: dir).isEmpty)
    }

    /// The stuck copy's backstop reads the file without making anything; only whole lines count.
    @Test func theBackstopReadsTheFileByTheByte() {
        func scan(_ s: String) -> (token: String?, ready: Bool, quit: Bool) {
            let b = Array(s.utf8)
            let r = b.withUnsafeBufferPointer { Handover.Sender.scan($0.baseAddress!, count: b.count) }
            return (r.token.map { String(decoding: b[$0..<($0 + 16)], as: UTF8.self) }, r.ready, r.quit)
        }
        let tok = "0123456789abcdef"
        #expect(scan("handover 7 100\nclaim 8 \(tok)\n").token == tok)
        #expect(scan("handover 7 100\nclaim 8 \(tok)").token == nil, "a line not yet whole")
        #expect(scan("claim 8 0123456789ABCDEF\n").token == nil, "not a token")
        #expect(scan("claim 8 short\n").token == nil)
        #expect(scan("claim 8 \(tok)\nclaim 9 fedcba9876543210\n").token == tok, "the first claim only")
        #expect(scan("claim 8 \(tok)\nready 8\n").ready && !scan("claim 8 \(tok)\nready 8").ready)
        #expect(!scan("claim 8 \(tok)\nready 9\n").ready, "a ready from another pid")
        #expect(!scan("claim 80 \(tok)\nready 8\n").ready && !scan("claim 8 \(tok)\nready 80\n").ready)
        #expect(!scan("ready 8\nclaim 8 \(tok)\n").ready, "a ready before the claim")
        #expect(!scan("ready 8\n").ready, "no claim")
        #expect(scan("quit\n").quit && !scan("quitting\n").quit)
        var digits = [UInt8](repeating: 0, count: 32)
        for v in [0, 7, 1_795_000_000] {
            let n = digits.withUnsafeMutableBufferPointer { Handover.Sender.digits(v, into: $0.baseAddress!) }
            #expect(String(decoding: digits.prefix(n), as: UTF8.self) == "\(v)\n")
        }
    }

    // MARK: 3 and 4. The handover, both sides

    /// The whole handover: the stuck copy asks, the new copy claims (and is answered), covers, says ready; only then
    /// does the stuck copy end. Its covers were up all the while.
    @Test func theStuckCopyEndsOnlyOnceTheNewCopyIsReady() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let now = 5000, tookAt = Date(timeIntervalSince1970: TimeInterval(t0 + 9))
        let newCopy: @Sendable () -> Void = {
            Thread.detachNewThread {
                guard let c = Handover.Claim.take(in: dir, running: [42], pid: 43, now: now, boot: "TEST-BOOT") else { steps.add("no claim"); return }
                steps.add("claimed")
                // The stuck copy let the running note's lock go before it asked: the new copy takes the note over.
                let notes = StallNote.atLaunch(cameBack: 1, pid: 43, in: dir, now: tookAt)
                steps.add(notes.mark != nil && notes.pen != nil ? "took the notes" : "notes locked")
                notes.mark?.close()
                guard c.awaitGo(timeout: 4.5) == .go(token: c.token) else { steps.add("no go"); return }
                steps.add("go")
                Thread.sleep(forTimeInterval: 0.2)          // drawing its covers
                steps.add("ready")
                c.ready()
            }
        }
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { now },
                          open: newCopy)
        let began = Date()
        r.stalled()
        r.stalled()                                         // the watchdog looks again a second later: nothing more
        #expect(steps.ended.wait(timeout: .now() + 20) == .success)
        // `ready` comes about 0.2 s in; the fallback would end it 5 s after the call returned.
        #expect(Date().timeIntervalSince(began) < HandoverRule.readyWait, "it ended on ready, not on the 5 s fallback")
        #expect(steps.list == ["claimed", "took the notes", "go", "ready", "end"], "\(steps.list)")
        #expect(text(dir, StallNote.runningFileName) == "running 43 \(t0 + 9) came-back 1\n")
        #expect(Handover.ledger(in: dir, boot: boot) == [now], "the new copy wrote its start first")
        let file = text(dir, Handover.fileName)
        #expect(file.hasPrefix("handover 42 5000\nclaim 43 "))
        #expect(file.components(separatedBy: "\n").filter { $0.hasPrefix("go ") }.count == 1, "one answer: \(file)")
        #expect(file.components(separatedBy: "\n").filter { $0.hasPrefix("handover ") }.count == 1, "one handover: \(file)")
    }

    /// A copy that came back stalls in turn: the file still holds the last handover's lines, `ready` among them. That
    /// old `ready` must not end it before its own new copy is up.
    @Test func anOldReadyLineDoesNotEndTheNextHandoverEarly() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.fileName, "handover 41 4000\nclaim 42 0123456789abcdef\ngo 0123456789abcdef\nready 42\n")
        let steps = Steps2()
        let now = 5000
        let newCopy: @Sendable () -> Void = {
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.3)          // Launch Services starting it
                guard let c = Handover.Claim.take(in: dir, running: [42], pid: 43, now: now, boot: "TEST-BOOT") else { steps.add("no claim"); return }
                guard c.awaitGo(timeout: 4.5) == .go(token: c.token) else { steps.add("no go"); return }
                steps.add("ready")
                c.ready()
            }
        }
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { now },
                          leave: { _, _ in Thread.sleep(forTimeInterval: 0.1) },   // the note takes a moment: the backstop is awake first
                          open: newCopy)
        r.stalled()
        #expect(steps.ended.wait(timeout: .now() + 20) == .success)
        #expect(steps.list == ["ready", "end"], "\(steps.list)")
    }

    /// A new copy only takes a fresh handover from a running copy of this app, once, within the limit.
    @Test func aClaimNeedsAFreshHandoverFromALiveCopy() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fresh = [HandoverLine.handover(pid: 42, at: 1000)], counted = [1000]
        #expect(Handover.mayClaim(fresh, running: [42], ledger: counted, now: 1005) == 42)
        #expect(Handover.mayClaim(fresh, running: [41], ledger: counted, now: 1005) == nil, "not a running copy")
        #expect(Handover.mayClaim(fresh, running: [42], ledger: counted, now: 1000 + HandoverRule.fresh + 1) == nil, "stale")
        #expect(Handover.mayClaim(fresh, running: [42], ledger: counted, now: 990) == nil, "from the future")
        #expect(Handover.mayClaim(fresh + [.claim(pid: 50, token: "0123456789abcdef")], running: [42], ledger: counted, now: 1005) == nil, "taken")
        #expect(Handover.mayClaim(fresh + [.quit], running: [42], ledger: counted, now: 1005) == nil)
        #expect(Handover.mayClaim([.limit(pid: 42, at: 1000)], running: [42], ledger: counted, now: 1005) == nil)
        #expect(Handover.mayClaim(fresh, running: [42], ledger: [600, 700, 800], now: 1005) == 42, "the third in the window")
        #expect(Handover.mayClaim(fresh, running: [42], ledger: [500, 600, 700, 1000], now: 1005) == nil, "past the limit, on disk")
        #expect(Handover.mayClaim(fresh, running: [42], ledger: [], now: 1005) == nil, "this start not counted")
        #expect(Handover.mayClaim([], running: [42], ledger: counted, now: 1005) == nil)
        // Two new copies at once: the first takes it, the second finds it taken.
        try put(dir, Handover.fileName, "handover 42 1000\n")
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [1000]))
        let a = Handover.Claim.take(in: dir, running: [42], pid: 50, now: 1002, boot: boot)
        let b = Handover.Claim.take(in: dir, running: [42], pid: 51, now: 1002, boot: boot)
        #expect(a != nil && b == nil)
    }

    /// A handover file written by hand, naming the copy that is running and working: the new copy claims it, but no
    /// stuck copy answers, so it does not go on (it is a second copy, and says so). Nothing loops: no copy asked for it.
    @Test func aForgedHandoverStartsNoSecondCopy() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, Handover.fileName, "handover 42 1000\n")
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 50, now: 1001, boot: boot) == nil, "no ledger: this start was never counted")
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [1000]))
        let c = try #require(Handover.Claim.take(in: dir, running: [42], pid: 50, now: 1001, boot: boot))
        #expect(c.awaitGo(timeout: 0.3) == nil, "no stuck copy answers")
        // A forged "go" for another token, or one written before the claim, does not count either.
        try put(dir, Handover.fileName, "handover 42 1000\ngo fedcba9876543210\n")
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 51, now: 1001, boot: boot) == nil, "not a lone handover line")
        // And a forged ledger cannot be used to start a loop: past the limit nothing is claimed at all.
        try put(dir, Handover.fileName, "handover 42 1000\n")
        try put(dir, Handover.ledgerName, RestartLedger.text(boot: boot, times: [990, 995, 999, 1000]))
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 52, now: 1001, boot: boot) == nil)
        try put(dir, Handover.ledgerName, "boot \(boot)\nnot a time\n")
        #expect(Handover.Claim.take(in: dir, running: [42], pid: 53, now: 1001, boot: boot) == nil, "unreadable counts as full")
    }

    // MARK: 5. The limit on disk, with every copy stalling

    /// Every copy stalls the moment it starts: each stuck copy counts its own start on disk before it asks for the next,
    /// so only `limit` new copies are asked for in the window, and the next stall says `limit`.
    @Test func theLimitHoldsWhenEveryCopyStalls() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        var taken = 0, asked = 0
        var pid: Int32 = 100
        for k in 0..<6 {
            let now = 2000 + k * 10
            let s = try #require(Handover.Sender(folder: dir, pid: pid, boot: boot, now: now))
            if s.begin(now: now, allowed: true) == .handingOver { asked += 1 }
            if Handover.Claim.take(in: dir, running: [pid], pid: pid + 1, now: now + 1, boot: boot) != nil { taken += 1 }
            pid += 1
        }
        #expect(asked == HandoverRule.limit && taken == HandoverRule.limit)
        #expect(Handover.ledger(in: dir, boot: boot).count == HandoverRule.limit)
        #expect(text(dir, Handover.fileName).hasPrefix("limit "))
        // Ten minutes later one more may take over.
        let s = try #require(Handover.Sender(folder: dir, pid: pid, boot: boot, now: 2700))
        #expect(s.begin(now: 2700, allowed: true) == .handingOver)
        #expect(Handover.Claim.take(in: dir, running: [pid], pid: pid + 1, now: 2701, boot: boot) != nil)
    }

    /// A stuck copy whose memory of the ledger is out of date (entries added on disk since its launch) still asks, but
    /// the claim reads the ledger on disk and is refused past the limit.
    @Test func aClaimReadsTheLedgerOnDisk() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try #require(Handover.Sender(folder: dir, pid: 100, boot: boot, now: 2000))
        let fd = open(dir.appendingPathComponent(Handover.ledgerName).path, O_WRONLY | O_APPEND)
        for t in [1990, 1995, 1999] { _ = Array("\(t)\n".utf8).withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) } }
        close(fd)
        #expect(s.begin(now: 2000, allowed: true) == .handingOver)
        #expect(Handover.ledger(in: dir, boot: boot).count == 4)
        #expect(Handover.Claim.take(in: dir, running: [100], pid: 101, now: 2001, boot: boot) == nil)
    }

    // MARK: 3. The fallbacks: today's end, said at the next launch

    @Test func noNewCopyReadyEndsTheStuckCopyAfterTheWait() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { 100 },
                          open: { steps.add("open") }, cap: 60)       // the cap far off: only the wait can end it
        let started = Date()
        r.stalled()
        #expect(steps.ended.wait(timeout: .now() + 30) == .success)
        let waited = Date().timeIntervalSince(started)
        #expect(waited >= HandoverRule.readyWait - 0.1 && waited < HandoverRule.readyWait + 10, "\(waited)")
        let next = RunEnding(folder: dir, pid: 44, now: Date(timeIntervalSince1970: TimeInterval(t0 + 60)), boot: boot,
                             end: {}, open: {}, startThread: { _ in })
        #expect(next.lastRun == .endedItself(at: Date(timeIntervalSince1970: TimeInterval(t0)),
                                             since: Date(timeIntervalSince1970: TimeInterval(t0)), tried: true))
    }

    @Test func aCallThatNeverReturnsEndsTheStuckCopyAfterTwoSeconds() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2(), stuck = DispatchSemaphore(value: 0)
        defer { stuck.signal() }
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, monotonic: { 100 }, open: { stuck.wait() }, cap: 60)
        let started = Date()
        Thread.detachNewThread { r.stalled() }
        #expect(steps.ended.wait(timeout: .now() + 30) == .success)
        let waited = Date().timeIntervalSince(started)
        #expect(waited >= HandoverRule.callWait - 0.1 && waited < HandoverRule.callWait + 10, "\(waited)")
    }

    /// The stuck copy ends once: the watchdog looks again every second, and the backstop and the end may race.
    @Test func theEndRunsOnce() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: { steps.add("end") }, monotonic: { 100 },
                          open: { steps.add("open") }, after: 0.05)
        r.quitting()
        for _ in 0..<5 { r.stalled() }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(steps.list == ["end"])
    }

    // MARK: 6. Quitting

    /// ⌃⌥⌘Q during the stall: the app ends at once, for good; a new copy already on its way sees `quit` and does not go
    /// on; the next launch says nothing.
    @Test func theQuitKeyDuringAStallEndsItForGood() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, now: Date(timeIntervalSince1970: TimeInterval(t0)), boot: boot,
                          end: { steps.add("end") }, clock: { 1_795_000_000 }, monotonic: { 3000 }, open: { steps.add("open") })
        r.stalled()
        let c = try #require(Handover.Claim.take(in: dir, running: [42], pid: 43, now: 3001, boot: boot))
        r.quitKey()
        #expect(steps.ended.wait(timeout: .now() + 10) == .success)
        #expect(c.awaitGo(timeout: 10) == .quit || c.quitAsked)
        #expect(c.quitAsked)
        // A new copy had claimed it, so the stuck copy left the running note to it; the new copy empties it on `quit`.
        #expect(text(dir, StallNote.runningFileName).hasPrefix("running 42 "))
        StallNote.clearRunning(in: dir)
        r.processEnded()
        let next = RunEnding(folder: dir, pid: 44, now: Date(timeIntervalSince1970: TimeInterval(t0 + 60)), boot: boot,
                             end: {}, open: {}, startThread: { _ in })
        #expect(next.lastRun == nil, "its owner chose this end: nothing to say")
    }

    /// Quit from the menu, the repair card, Remove or macOS (log out, shut down) first: a stall after it ends the app
    /// with no new copy.
    @Test func aRunItsOwnerQuitNeverStartsAgain() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, boot: boot, end: { steps.add("end") }, monotonic: { 100 },
                          open: { steps.add("open") })
        r.quitting()
        r.stalled()
        #expect(steps.ended.wait(timeout: .now() + 10) == .success)
        #expect(steps.list == ["end"])
        #expect(text(dir, Handover.fileName).isEmpty)
    }

    /// The session ending (loginwindow's notifications, read without the main thread): a stall then starts nothing.
    @Test func aStallWhileTheSessionEndsStartsNothing() throws {
        let tag = UUID().uuidString
        let endName = "local.test.safesightmac.ending.\(tag)", cancelName = "local.test.safesightmac.cancelled.\(tag)"
        let session = SessionEnd(ending: [endName], cancelled: [cancelName])
        // notifyd passes a post on within a few milliseconds; wait up to 10 s for it (CI can stall for seconds).
        func soon(_ want: Bool) -> Bool {
            for _ in 0..<2000 { if session.isEnding() == want { return true }; usleep(5_000) }
            return false
        }
        #expect(!session.isEnding())
        notify_post(endName)
        #expect(soon(true))
        #expect(session.isEnding(), "stays so")
        notify_post(cancelName)
        #expect(soon(false), "cancelled")
        notify_post(endName)
        #expect(soon(true))
        // Both between two checks: it counts as ending.
        let both = SessionEnd(ending: [endName], cancelled: [cancelName])
        let sawCancel = SessionEnd(ending: [cancelName], cancelled: []), sawEnd = SessionEnd(ending: [endName], cancelled: [])
        notify_post(cancelName); notify_post(endName)
        // Until both posts have reached notifyd (seen by two other watchers), not a fixed wait.
        var arrived = false
        for _ in 0..<2000 where !arrived { arrived = sawCancel.isEnding() && sawEnd.isEnding(); if !arrived { usleep(5_000) } }
        #expect(arrived)
        #expect(both.isEnding(), "an end and a cancel together count as ending")
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let steps = Steps2()
        let r = RunEnding(folder: dir, pid: 42, boot: boot, sessionEnding: { session.isEnding() }, end: { steps.add("end") },
                          monotonic: { 100 }, open: { steps.add("open") })
        r.stalled()
        #expect(steps.ended.wait(timeout: .now() + 10) == .success)
        #expect(steps.list == ["end"])
    }

    /// The quit key is read only while the main thread is silent, and acts once.
    @Test func theQuitKeyIsReadOnlyDuringASilence() {
        let steps = Steps2()
        let down = Atomic(false)
        let w = QuitKeyWatch(pressed: { _ in down.load(ordering: .relaxed) }, action: { steps.add("quit") })
        #expect(!w.watching)
        w.mainThreadSilent(true)
        #expect(w.watching)
        #expect(!w.look())
        down.store(true, ordering: .relaxed)
        #expect(w.look())
        #expect(!w.look(), "once")
        w.mainThreadSilent(false)
        #expect(!w.watching)
        #expect(steps.list == ["quit"])
    }

    // MARK: 7 and 8. What the next launch says

    @Test func theNextLaunchSaysHowTheLastRunEnded() throws {
        let at = Date(timeIntervalSince1970: TimeInterval(t0)), since = Date(timeIntervalSince1970: TimeInterval(t0 - 600))
        let running = StallNote.Running(pid: 9, since: t0 - 600)
        #expect(LastRun.from(note: at, running: running, handover: [.limit(pid: 9, at: 5)]) == .stayedClosed(at: at, times: 3))
        #expect(LastRun.from(note: at, running: running, handover: [.handover(pid: 9, at: 5)]) == .endedItself(at: at, since: since, tried: true))
        #expect(LastRun.from(note: at, running: running, handover: []) == .endedItself(at: at, since: since, tried: false))
        #expect(LastRun.from(note: at, running: running, handover: [.nocount(pid: 9, at: 5)]) == .notCounted(at: at, since: since))
        // A handover file from another run (its pid not the running note's) says nothing about this one.
        for other in [HandoverLine.limit(pid: 8, at: 5), .handover(pid: 8, at: 5), .nocount(pid: 8, at: 5)] {
            #expect(LastRun.from(note: at, running: running, handover: [other]) == .endedItself(at: at, since: since, tried: false), "\(other)")
            #expect(LastRun.from(note: at, running: nil, handover: [other]) == .endedItself(at: at, since: nil, tried: false), "\(other)")
        }
        #expect(LastRun.from(note: nil, running: StallNote.Running(pid: 9, since: t0 - 600, cameBack: 2), handover: [])
                == .closedUnexpectedly(since: since, cameBack: 2))
        let f: (Date) -> String = { _ in "14:02" }
        #expect(LastRun.cameBack(at: at, times: 1).menuText(f) ==
                "At 14:02, SafeSight Mac Testing stopped responding, so it started again by itself. The new copy covered every display before the old one closed.")
        #expect(LastRun.notCounted(at: at, since: nil).menuText(f) == AppText.testingNotCounted(at: "14:02"))
        #expect(LastRun.notCounted(at: at, since: since).reportText ==
                "stopped responding at \(ISO8601DateFormatter().string(from: at)) and stayed closed: its restarts could not be counted (running since \(ISO8601DateFormatter().string(from: since)))")
        #expect(LastRun.notCounted(at: at, since: nil).menuText(f) != LastRun.stayedClosed(at: at, times: 3).menuText(f))
        #expect(LastRun.stayedClosed(at: at, times: 3).menuText(f) ==
                "Last time, SafeSight Mac Testing stopped responding at 14:02. It had already started again by itself 3 times in 10 minutes, so it stayed closed, and its covers came down then.")
        #expect(LastRun.closedUnexpectedly(since: at, cameBack: 1).menuText(f) ==
                "Last time, SafeSight Mac Testing closed without being quit. It had started again by itself after it stopped responding, and had been running since 14:02; its covers came down when it closed.")
        #expect(LastRun.endedItself(at: at, since: nil, tried: true).menuText(f) ==
                "Last time, SafeSight Mac Testing stopped responding at 14:02. It asked to start again by itself, but no new copy was ready in time, so it closed, and its covers came down then.")
        let iso = ISO8601DateFormatter().string(from: at)
        #expect(LastRun.cameBack(at: at, times: 2).reportText == "stopped responding at \(iso) and started again by itself, covers kept up (2 in 10 minutes)")
        #expect(LastRun.closedUnexpectedly(since: at, cameBack: 1).reportText == "closed without being quit (running since \(iso), after starting again by itself)")
        for s in [AppText.testingCameBack(at: "12:00"), AppText.testingStayedClosed(at: "12:00", times: 3, minutes: 10),
                  AppText.testingEndedItselfTried(at: "12:00"), AppText.testingClosedUnexpectedlyAfterComingBack(since: "12:00"),
                  AppText.testingNotCounted(at: "12:00"), AppText.testingOtherCopyEnding, AppText.testingWaitingForOldCopy] {
            #expect(AppText.testingAll.contains(s))
            for word in ["watch", "monitor", "detect", "caught", "track"] { #expect(!s.lowercased().contains(word), "\(s)") }
        }
    }

    /// A copy that took over says it came back, and its running line says so too, so if it is later closed some other
    /// way the next launch says it had come back.
    @Test func aCopyThatTookOverSaysItCameBack() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try put(dir, StallNote.fileName, "\(t0)\n")
        try put(dir, StallNote.runningFileName, "running 42 \(t0 - 600)\n")
        let r = RunEnding(folder: dir, pid: 43, now: Date(timeIntervalSince1970: TimeInterval(t0 + 2)), claimed: 1, boot: boot,
                          end: {}, open: {}, startThread: { _ in })
        #expect(r.lastRun == .cameBack(at: Date(timeIntervalSince1970: TimeInterval(t0)), times: 1))
        #expect(text(dir, StallNote.runningFileName) == "running 43 \(t0 + 2) came-back 1\n")
        r.processEnded()
        let next = RunEnding(folder: dir, pid: 44, now: Date(timeIntervalSince1970: TimeInterval(t0 + 99)), boot: boot,
                             end: {}, open: {}, startThread: { _ in })
        #expect(next.lastRun == .closedUnexpectedly(since: Date(timeIntervalSince1970: TimeInterval(t0 + 2)), cameBack: 1))
    }

    /// The new copy says it is ready only once a drawing covers every listed display whole.
    @Test func readyOnlyOnceEveryListedDisplayIsCoveredWhole() {
        #expect(Handover.coversEveryDisplay(whole: [1, 2], listed: [1, 2]))
        #expect(Handover.coversEveryDisplay(whole: [2, 1, 3], listed: [1, 2]), "a canvas kept for a display that left")
        #expect(!Handover.coversEveryDisplay(whole: [1], listed: [1, 2]), "one display still bare")
        #expect(!Handover.coversEveryDisplay(whole: [], listed: [1]))
        #expect(!Handover.coversEveryDisplay(whole: [1], listed: []), "no display listed: not ready")
    }

    /// ... and only once the window server lists its canvases on screen over every listed display.
    @Test func readyOnlyOnceTheWindowServerShowsTheCanvases() {
        func w(_ pid: Int32, _ layer: Int, _ r: CGRect, onscreen: Bool = true) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowIsOnscreen as String: NSNumber(value: onscreen), kCGWindowBounds as String: r.dictionaryRepresentation]
        }
        let a = CGRect(x: 0, y: 0, width: 1024, height: 768), b = CGRect(x: 1024, y: 0, width: 1920, height: 1080)
        #expect(Handover.canvasesShown([w(9, 1990, a), w(9, 1990, b)], pid: 9, level: 1990, displays: [a, b]))
        #expect(!Handover.canvasesShown([w(9, 1990, a)], pid: 9, level: 1990, displays: [a, b]), "one display not yet")
        #expect(!Handover.canvasesShown([w(8, 1990, a)], pid: 9, level: 1990, displays: [a]), "the stuck copy's canvas")
        #expect(!Handover.canvasesShown([w(9, 0, a)], pid: 9, level: 1990, displays: [a]), "another window of its own")
        #expect(!Handover.canvasesShown([w(9, 1990, a.insetBy(dx: 10, dy: 10))], pid: 9, level: 1990, displays: [a]), "not whole")
        #expect(!Handover.canvasesShown([w(9, 1990, a, onscreen: false)], pid: 9, level: 1990, displays: [a]))
        #expect(!Handover.canvasesShown([w(9, 1990, a)], pid: 9, level: 1990, displays: []))
        #expect(!Handover.canvasesShown([], pid: 9, level: 1990, displays: [a]))
    }

    @Test func theLinesRoundTrip() {
        let lines: [HandoverLine] = [.handover(pid: 4, at: 100), .limit(pid: 4, at: 100), .claim(pid: 5, token: "0123456789abcdef"),
                                     .go(token: "0123456789abcdef"), .ready(pid: 5), .quit]
        #expect(HandoverLine.parse(lines.map(\.text).joined()) == lines)
        #expect(HandoverLine.parse("handover x 1\nclaim 5 nothex\nready 0\nquit now\n\n") == [])
    }
}
