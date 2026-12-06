// SPDX-License-Identifier: Apache-2.0
// How the Testing edition starts again after its stall watchdog ends it: the stuck copy asks Launch Services for a new
// copy of the app and keeps its own covers up, frozen, until the new copy says its covers are on screen over every
// display macOS lists; only then does it end. The new copy keeps every display covered whole until the stuck copy has
// ended and a frame captured after that has been judged (docs/TESTING-EDITION.md).
//
// Two small files in the app's own folder carry everything (the sandbox drops launch arguments):
//
// - The handover file (`handover.txt`), one line per step:
//     handover <pid> <t>    the stuck copy, at the end: a new copy may take over from it
//     limit <pid> <t>       the stuck copy, at the end: it has started again too often, so it ends without one
//     nocount <pid> <t>     the stuck copy, at the end: it could not count this start in the ledger, so it ends without one
//     claim <pid> <token>   the new copy, at launch: it takes this handover (once only)
//     go <token>            the stuck copy, from its backstop thread: yes, that claim is answered by the copy that is stuck
//     ready <pid>           the new copy: every display is covered whole and on screen
//     quit                  the owner quit during the stall or the handover: no copy goes on
//   `t` is seconds since the Mac started (`Monotonic`), not the wall clock, so setting the clock changes nothing.
// - The restart ledger (`restarts.txt`): the boot session it belongs to, then the time (`Monotonic`) of every start
//   again. A new boot starts it afresh. Each launch writes it whole to a new file and moves that over the old one (it is
//   never emptied first), then keeps it open for appending. The stuck copy appends its own entry before it asks for a
//   new copy, so every start again counts, whether the new copy takes over or comes too late to.
//
// The limit is kept on disk and fails closed: the stuck copy asks for no new copy when the ledger already holds `limit`
// starts in the last `window` seconds, when its entry could not be written whole, or when the ledger could not be read
// or written at launch; a ledger that is there but will not read as one counts as full. A new copy claims only while
// the ledger on disk holds this start and no more than `limit` in the window. Deleting the ledger by hand starts the
// count afresh. A handover line that is not fresh, or does not name a live copy of this app, is not taken; and a copy
// that claims one goes on only once the stuck copy answers its claim (`go`), which only a copy that is really stuck at
// its end does: a line written by hand cannot start a loop or a second copy beside a working one.
//
// The stuck copy's part is made at launch (the lines' fixed parts, the buffers, the open file), so its end makes nothing
// but what Launch Services makes, and takes no lock of the app's own. Its backstop thread ends it once the new copy is
// ready, or `readyWait` after the call to Launch Services returned without one, or `callWait` after that call began if
// it never returned: as before this, the covers then go with it.
import AppKit
import Darwin
import Foundation
import Synchronization

/// Seconds since the Mac started, counting sleep: the clock the handover and the restart ledger use. It is
/// `CLOCK_MONOTONIC_RAW`, which Apple's clock_gettime(3) describes as "unaffected by frequency or time adjustments", and
/// only `CLOCK_REALTIME` can be set: setting the date and time neither steps nor slews it.
public enum Monotonic {
    public static func now() -> Int { Int(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000_000) }
    public static func nanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    /// This boot's session identifier (`kern.bootsessionuuid`), or the boot time if that cannot be read.
    public static func bootID() -> String {
        var size = 0
        if sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.bootsessionuuid", &buf, &size, nil, 0) == 0 {
                let s = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if !s.isEmpty { return s }
            }
        }
        var tv = timeval(), len = MemoryLayout<timeval>.size
        if sysctlbyname("kern.boottime", &tv, &len, nil, 0) == 0 { return "boot-\(tv.tv_sec)" }
        return "unknown"
    }
}

/// The rule, apart from the files and the process.
public enum HandoverRule {
    /// At most this many starts again in `window` seconds; past that the app stays ended.
    public static let limit = 3
    /// Seconds.
    public static let window = 600
    /// A handover line older than this (seconds) is not taken: the copy that wrote it has ended by then.
    public static let fresh = 15
    /// The stuck copy ends this long after the call to Launch Services began, if the call never returned.
    public static let callWait: TimeInterval = 2
    /// The stuck copy ends this long after the call returned, if no new copy said it was ready.
    public static let readyWait: TimeInterval = 5
    /// A new copy that claimed a handover waits this long for the stuck copy's answer before it counts as a second copy.
    public static let goWait: TimeInterval = 2

    /// The starts that still count at `now` (seconds, `Monotonic`): those in the last `window` seconds, and any ahead of
    /// `now` (a ledger from elsewhere): a clock can never allow more.
    public static func recent(_ times: [Int], now: Int) -> [Int] { times.filter { $0 > now - window } }

    /// Whether one more start again is allowed at `now`.
    public static func allowed(_ times: [Int], now: Int) -> Bool { recent(times, now: now).count < limit }

    /// Whether a new copy may claim at `now`: the stuck copy's own entry is in, so the window holds at least one start
    /// and no more than `limit`.
    public static func claimable(_ times: [Int], now: Int) -> Bool { (1...limit).contains(recent(times, now: now).count) }
}

/// One line of the handover file.
public enum HandoverLine: Equatable, Sendable {
    case handover(pid: Int32, at: Int)
    case limit(pid: Int32, at: Int)
    /// This start could not be counted in the ledger, so no new copy was asked for.
    case nocount(pid: Int32, at: Int)
    case claim(pid: Int32, token: String)
    case go(token: String)
    case ready(pid: Int32)
    case quit

    public var text: String {
        switch self {
        case let .handover(pid, at): return "handover \(pid) \(at)\n"
        case let .limit(pid, at): return "limit \(pid) \(at)\n"
        case let .nocount(pid, at): return "nocount \(pid) \(at)\n"
        case let .claim(pid, token): return "claim \(pid) \(token)\n"
        case let .go(token): return "go \(token)\n"
        case let .ready(pid): return "ready \(pid)\n"
        case .quit: return "quit\n"
        }
    }

    /// Every line that reads as one; anything else is skipped.
    public static func parse(_ text: String) -> [HandoverLine] {
        text.split(separator: "\n").compactMap { raw in
            let w = raw.split(separator: " ").map(String.init)
            func pid(_ s: String) -> Int32? { Int32(s).flatMap { $0 > 0 ? $0 : nil } }
            switch (w.first, w.count) {
            case ("handover", 3): if let p = pid(w[1]), let t = Int(w[2]) { return .handover(pid: p, at: t) }
            case ("limit", 3): if let p = pid(w[1]), let t = Int(w[2]) { return .limit(pid: p, at: t) }
            case ("nocount", 3): if let p = pid(w[1]), let t = Int(w[2]) { return .nocount(pid: p, at: t) }
            case ("claim", 3): if let p = pid(w[1]), Handover.isToken(w[2]) { return .claim(pid: p, token: w[2]) }
            case ("go", 2): if Handover.isToken(w[1]) { return .go(token: w[1]) }
            case ("ready", 2): if let p = pid(w[1]) { return .ready(pid: p) }
            case ("quit", 1): return .quit
            default: break
            }
            return nil
        }
    }
}

/// The restart ledger's text.
public enum RestartLedger {
    /// What a ledger holds.
    public enum Contents: Equatable, Sendable {
        /// This boot's starts again.
        case times([Int])
        /// None yet (no file, an empty one, or another boot's).
        case none
        /// Something that does not read as a ledger: counts as full.
        case unreadable
    }

    /// Reads `text` strictly: a `boot <id>` line, then one number a line. The last line may lack its newline (an append
    /// cut short); it still counts if it is a number.
    public static func contents(_ text: String, boot: String) -> Contents {
        if text.isEmpty { return .none }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        guard let first = lines.first, first.hasPrefix("boot "), first.count > 5 else { return .unreadable }
        var times: [Int] = []
        for l in lines.dropFirst() {
            guard !l.isEmpty, l.allSatisfy({ $0.isASCII && $0.isNumber }), let t = Int(l) else { return .unreadable }
            times.append(t)
        }
        return first == "boot " + boot ? .times(times) : .none
    }

    /// The times in `text` (seconds, `Monotonic`), if it reads as this boot's ledger; none otherwise.
    public static func times(_ text: String, boot: String) -> [Int] {
        if case let .times(t) = contents(text, boot: boot) { return t }
        return []
    }

    public static func text(boot: String, times: [Int]) -> String {
        "boot \(boot)\n" + times.map { "\($0)\n" }.joined()
    }
}

public enum Handover {
    public static let fileName = TestingIdentifiers.handoverFile
    public static let ledgerName = TestingIdentifiers.restartsFile

    /// A claim's token: 16 lowercase hexadecimal digits.
    static func isToken(_ s: String) -> Bool { s.count == 16 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase } }
    static func newToken() -> String { (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined() }

    /// Whether a new copy may take over, from the handover file's lines: the first is a handover from a copy of this app
    /// that is running now (`running`), written no more than `fresh` seconds ago, nothing has claimed, readied or quit it
    /// since, and the ledger holds this start and no more than `limit` in the window (`HandoverRule.claimable`).
    /// Returns the stuck copy's pid.
    public static func mayClaim(_ lines: [HandoverLine], running: [Int32], ledger: [Int], now: Int) -> Int32? {
        guard case let .handover(pid, at)? = lines.first, running.contains(pid), now - at >= 0, now - at <= HandoverRule.fresh,
              lines.count == 1, HandoverRule.claimable(ledger, now: now) else { return nil }
        return pid
    }

    /// Whether a drawing covers every listed display whole (`whole`: the drawn display ids whose cover is whole). A new
    /// copy says it is ready only after such a drawing; with no display listed, none is ready.
    public static func coversEveryDisplay(whole: [UInt32], listed: [UInt32]) -> Bool {
        !listed.isEmpty && Set(listed).isSubset(of: Set(whole))
    }

    /// Whether the window server's list (`CGWindowListCopyWindowInfo`, on-screen windows) shows windows of `pid` at
    /// `level` whose bounds hold every one of `displays` (global, top-left): the new copy's canvases on screen. Only the
    /// owner's pid, the layer and the bounds are read. With no display, false.
    public static func canvasesShown(_ list: [[String: Any]], pid: Int32, level: Int, displays: [CGRect]) -> Bool {
        guard !displays.isEmpty else { return false }
        let mine: [CGRect] = list.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == level,
                  (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue != false,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return r
        }
        return displays.allSatisfy { d in mine.contains { $0.insetBy(dx: -1, dy: -1).contains(d) } }
    }

    // MARK: The files

    static func url(_ name: String, in folder: URL) -> URL { folder.appendingPathComponent(name) }

    static func read(_ fd: Int32) -> String {
        var data = [UInt8](repeating: 0, count: 4096)
        let n = pread(fd, &data, data.count, 0)
        return n > 0 ? String(decoding: data.prefix(n), as: UTF8.self) : ""
    }

    static func append(_ fd: Int32, _ line: HandoverLine) {
        let bytes = Array(line.text.utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
    }

    /// Opens the handover file for reading and appending (made if missing; the folder is StallNote's, made at launch).
    /// Nil if it cannot be opened.
    static func open(in folder: URL) -> Int32? {
        let fd = Darwin.open(url(fileName, in: folder).path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        return fd >= 0 ? fd : nil
    }

    /// The ledger as it is on disk: no file is `.none`; one that cannot be read, or is longer than a ledger ever is, is
    /// `.unreadable`.
    public static func readLedger(in folder: URL, boot: String) -> RestartLedger.Contents {
        let fd = Darwin.open(url(ledgerName, in: folder).path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)   // a FIFO never blocks
        if fd < 0 { return errno == ENOENT ? .none : .unreadable }
        defer { close(fd) }
        var data = [UInt8](repeating: 0, count: 4096)
        let n = pread(fd, &data, data.count, 0)
        guard n >= 0, n < data.count else { return .unreadable }
        return RestartLedger.contents(String(decoding: data.prefix(n), as: UTF8.self), boot: boot)
    }

    /// The ledger's times for this boot (none if it is missing, another boot's, or unreadable).
    public static func ledger(in folder: URL, boot: String) -> [Int] {
        if case let .times(t) = readLedger(in: folder, boot: boot) { return t }
        return []
    }

    /// At launch: the ledger written whole to a new file, which is then moved over the old one, so the ledger is never
    /// emptied first; then opened for appending. Nil if any step failed (then no new copy is asked for).
    static func rewriteLedger(_ times: [Int], in folder: URL, boot: String) -> Int32? {
        let path = url(ledgerName, in: folder).path, temp = path + ".new"
        let fd = Darwin.open(temp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let bytes = Array(RestartLedger.text(boot: boot, times: times).utf8)
        let n = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) }
        let closed = close(fd) == 0
        guard n == bytes.count, closed, rename(temp, path) == 0 else { _ = unlink(temp); return nil }
        let out = Darwin.open(path, O_WRONLY | O_APPEND | O_CLOEXEC)
        return out >= 0 ? out : nil
    }

    /// Whether another copy that is running (`running`) is ending after a stall: the handover file's first line is its
    /// handover, `limit` or `nocount`. A launch that cannot take over then says to open the app again in a moment,
    /// rather than that it is already running.
    public static func otherCopyIsEnding(_ lines: [HandoverLine], running: [Int32]) -> Bool {
        switch lines.first {
        case let .handover(p, _)?, let .limit(p, _)?, let .nocount(p, _)?: return running.contains(p)
        default: return false
        }
    }

    /// What the handover file says at a launch by the owner: how the last stall's end went, for the report.
    public static func leftover(in folder: URL) -> [HandoverLine] {
        guard let data = FileManager.default.contents(atPath: url(fileName, in: folder).path) else { return [] }
        return HandoverLine.parse(String(decoding: data.prefix(4096), as: UTF8.self))
    }

    // MARK: The new copy

    /// A new copy's claim on a handover, made at its launch.
    public final class Claim: @unchecked Sendable {
        public let token: String
        public let stuckPID: Int32
        /// How many starts again the ledger holds in the window, this one included.
        public let times: Int
        private let fd: Int32
        private let pid: Int32

        init(fd: Int32, token: String, stuckPID: Int32, pid: Int32, times: Int) {
            self.fd = fd; self.token = token; self.stuckPID = stuckPID; self.pid = pid; self.times = times
        }

        /// Tries for the file's lock this many times, `lockPoll` seconds apart, then gives up (no claim).
        static let lockTries = 50
        static let lockPoll: useconds_t = 10_000

        /// At launch, with another copy of this app running (`running`, its pids): takes the handover if `mayClaim`
        /// allows it, under a lock on the file so two new copies cannot both take it. The ledger is only read: the stuck
        /// copy wrote this start into it before it asked for a new copy, and a ledger that is missing or unreadable
        /// allows no claim. Nil when there is nothing to take.
        public static func take(in folder: URL, running: [Int32], pid: Int32 = getpid(), now: Int = Monotonic.now(),
                                boot: String = Monotonic.bootID()) -> Claim? {
            guard !running.isEmpty, let fd = Handover.open(in: folder) else { return nil }
            var locked = false
            for i in 0..<lockTries {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 { locked = true; break }
                if i + 1 < lockTries { usleep(lockPoll) }
            }
            guard locked else { close(fd); return nil }
            guard case let .times(ledger) = Handover.readLedger(in: folder, boot: boot),
                  let stuck = mayClaim(HandoverLine.parse(Handover.read(fd)), running: running, ledger: ledger, now: now) else {
                flock(fd, LOCK_UN); close(fd); return nil
            }
            let token = Handover.newToken()
            Handover.append(fd, .claim(pid: pid, token: token))
            flock(fd, LOCK_UN)
            return Claim(fd: fd, token: token, stuckPID: stuck, pid: pid, times: HandoverRule.recent(ledger, now: now).count)
        }

        /// The stuck copy's answer: `.go` once it answered this claim, `.quit` if its owner quit during the stall, nil
        /// if neither came in `timeout` seconds (then this copy is a second copy, and does not go on). Timed by
        /// `Monotonic`, so a clock change cannot stretch it.
        public func awaitGo(timeout: TimeInterval = HandoverRule.goWait, poll: TimeInterval = 0.02) -> HandoverLine? {
            let end = Monotonic.nanos() + UInt64(max(0, timeout) * 1_000_000_000)
            repeat {
                let lines = HandoverLine.parse(Handover.read(fd))
                if lines.contains(.quit) { return .quit }
                if lines.contains(.go(token: token)) { return .go(token: token) }
                Thread.sleep(forTimeInterval: poll)
            } while Monotonic.nanos() < end
            return nil
        }

        /// Whether the owner quit during the stall (a `quit` line).
        public var quitAsked: Bool { HandoverLine.parse(Handover.read(fd)).contains(.quit) }

        /// Every display is covered whole and on screen: the stuck copy may end.
        public func ready() { Handover.append(fd, .ready(pid: pid)) }
    }
}

extension Handover {
    /// The stuck copy's part, made at launch. `begin` runs on the watchdog's thread at the end; `awaitEnd` on the
    /// backstop's thread; `quit` on the quit key's thread or the main thread. None of them makes anything or takes a lock
    /// of the app's own: they fill digits into memory made here, write with plain `write` calls, and read with `pread`.
    /// A write that hangs (a stuck disk) is ended by `StallExit`'s hard cap, which does no I/O.
    public final class Sender: @unchecked Sendable {
        /// What `begin` did.
        /// `stoodDown`: the owner quit while this end was being decided; nothing is asked for, a `quit` line is written,
        /// and the quitting path, which is under way on another thread, ends the app (the cap backs it up).
        public enum Began: Equatable, Sendable { case handingOver, limitReached, notCounted, notAllowed, stoodDown }

        private let fd: Int32
        /// The ledger's append side (`LedgerAppender`): nothing counts if it could not be read or written at launch.
        private let ledger: LedgerAppender
        /// The ledger's times at launch (this boot, in the window or ahead of it).
        private let earlier: UnsafeMutablePointer<Int>
        private let earlierCount: Int
        /// "handover <pid> ", "limit <pid> " and "nocount <pid> ", then room for the time and a newline.
        private let handoverLine: UnsafeMutablePointer<UInt8>, handoverPrefix: Int
        private let limitLine: UnsafeMutablePointer<UInt8>, limitPrefix: Int
        private let nocountLine: UnsafeMutablePointer<UInt8>, nocountPrefix: Int
        static let room = 64
        /// "go " then a claim's token and a newline.
        private let goLine: UnsafeMutablePointer<UInt8>
        /// What `awaitEnd` (the backstop's thread) reads the file into, and what `claimed` (the main thread) does.
        private let readBuffer: UnsafeMutablePointer<UInt8>
        private let claimBuffer: UnsafeMutablePointer<UInt8>
        private static let readSize = 4096
        private let open: @Sendable () -> Void
        private let clockNanos: @Sendable () -> UInt64
        /// 0 not begun, 5 deciding (nothing of this end in the file yet), 1 calling Launch Services, 2 the call returned,
        /// 3 not handing over.
        private let phase = Atomic<Int>(0)
        private let callStarted = Atomic<UInt64>(0)
        private let callReturned = Atomic<UInt64>(0)
        private let quitting = Atomic<Bool>(false)

        /// `folder`: the app's own folder. `boot`, `now`: this boot and the time since the Mac started (`Monotonic`), to
        /// read and write the ledger afresh. `open` asks Launch Services for a new copy of this app
        /// (`Handover.openNewCopy`; a stand-in in tests). Nil if the handover file cannot be opened.
        public init?(folder: URL, pid: Int32 = getpid(), boot: String = Monotonic.bootID(), now: Int = Monotonic.now(),
                     open: @escaping @Sendable () -> Void = Handover.openNewCopy,
                     clockNanos: @escaping @Sendable () -> UInt64 = { Monotonic.nanos() }) {
            guard let fd = Handover.open(in: folder) else { return nil }
            self.fd = fd
            var kept: [Int] = []
            var ledgerFD: Int32 = -1
            switch Handover.readLedger(in: folder, boot: boot) {
            case let .times(t):
                kept = HandoverRule.recent(t, now: now)
                ledgerFD = Handover.rewriteLedger(kept, in: folder, boot: boot) ?? -1
            case .none:
                ledgerFD = Handover.rewriteLedger([], in: folder, boot: boot) ?? -1
            case .unreadable:
                break                                   // left as it is: nothing can be counted, so nothing is asked for
            }
            ledger = LedgerAppender(fd: ledgerFD, path: Handover.url(Handover.ledgerName, in: folder).path)
            kept = Array(kept.suffix(HandoverRule.limit * 4))
            earlier = .allocate(capacity: max(1, kept.count))
            for (i, t) in kept.enumerated() { earlier[i] = t }
            earlierCount = kept.count
            func prepared(_ prefix: String) -> (UnsafeMutablePointer<UInt8>, Int) {
                let p = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.room)
                p.initialize(repeating: 0, count: Self.room)
                let bytes = Array(prefix.utf8)
                for (i, b) in bytes.enumerated() { p[i] = b }
                return (p, bytes.count)
            }
            (handoverLine, handoverPrefix) = prepared("handover \(pid) ")
            (limitLine, limitPrefix) = prepared("limit \(pid) ")
            (nocountLine, nocountPrefix) = prepared("nocount \(pid) ")
            goLine = .allocate(capacity: 3 + 16 + 1)
            goLine.initialize(repeating: 0, count: 20)
            goLine[0] = 0x67; goLine[1] = 0x6f; goLine[2] = 0x20; goLine[19] = 0x0a      // "go " ... "\n"
            readBuffer = .allocate(capacity: Self.readSize)
            readBuffer.initialize(repeating: 0, count: Self.readSize)
            claimBuffer = .allocate(capacity: Self.readSize)
            claimBuffer.initialize(repeating: 0, count: Self.readSize)
            self.open = open
            self.clockNanos = clockNanos
        }

        /// The end, on the watchdog's thread. The handover file is emptied first, so it holds this end's lines only (an
        /// older stall's would tell the next launch the wrong thing). Past the limit, a `limit` line and nothing more; if
        /// this start cannot be written whole into the ledger, a `nocount` line and nothing more; otherwise this start
        /// appended to the ledger, a `handover` line, `handingOver` (just before the call: the running note's lock goes
        /// then) and the call to Launch Services. `allowed` false (quit, log out, shut down): nothing is written. Once only.
        public func begin(now: Int, allowed: Bool, handingOver: () -> Void = {}) -> Began {
            let may = allowed && !quitting.load(ordering: .sequentiallyConsistent)
            guard phase.compareExchange(expected: 0, desired: may ? 5 : 3, ordering: .sequentiallyConsistent).exchanged else {
                return .notAllowed
            }
            _ = ftruncate(fd, 0)
            guard may else { return .notAllowed }
            var recent = 0
            for i in 0..<earlierCount where earlier[i] > now - HandoverRule.window { recent += 1 }
            let full = recent >= HandoverRule.limit
            let counted = !full && ledger.append(now)
            if quitting.load(ordering: .sequentiallyConsistent) { return standingDown() }
            if !counted {
                phase.store(3, ordering: .sequentiallyConsistent)
                let (line, prefix) = full ? (limitLine, limitPrefix) : (nocountLine, nocountPrefix)
                let n = Self.digits(now, into: line + prefix)
                _ = write(fd, line, prefix + n)
                return full ? .limitReached : .notCounted
            }
            let n = Self.digits(now, into: handoverLine + handoverPrefix)
            _ = write(fd, handoverLine, handoverPrefix + n)
            callStarted.store(clockNanos(), ordering: .sequentiallyConsistent)
            // The owner may have quit while the line was written: then no new copy is asked for.
            if quitting.load(ordering: .sequentiallyConsistent) { return standingDown() }
            phase.store(1, ordering: .sequentiallyConsistent)
            handingOver()
            open()
            callReturned.store(clockNanos(), ordering: .sequentiallyConsistent)
            phase.store(2, ordering: .sequentiallyConsistent)
            return .handingOver
        }

        /// `begin` saw the owner quit: nothing more is begun, and a `quit` line goes in again (this end's emptying of the
        /// file may have come after the one `quit` wrote).
        private func standingDown() -> Began {
            phase.store(3, ordering: .sequentiallyConsistent)
            writeQuit()
            return .stoodDown
        }

        /// A `quit` line, from memory on the stack: nothing is made.
        private func writeQuit() {
            var q: (UInt8, UInt8, UInt8, UInt8, UInt8) = (0x71, 0x75, 0x69, 0x74, 0x0a)    // "quit\n"
            _ = withUnsafeBytes(of: &q) { write(fd, $0.baseAddress!, 5) }
        }

        /// The owner quit: a `quit` line, so no new copy goes on, and nothing is begun from now on. Then the caller ends
        /// the app.
        /// The line is written before the flag is set: `awaitEnd` stops answering claims once the flag is set, and a
        /// `begin` still deciding gives up once it sees it (its own emptying of the file can then only erase a `quit`
        /// line that no new copy could ever need, since none was asked for).
        public func quit() {
            writeQuit()
            quitting.store(true, ordering: .sequentiallyConsistent)
        }

        /// The owner quits (the menu, the repair card, Remove, macOS, or the quit key). Before any stall's end has begun:
        /// none will (false). Once one has: a `quit` line (true), so a new copy that claimed it ends, and none can claim
        /// it any more.
        public func standDown() -> Bool {
            if phase.compareExchange(expected: 0, desired: 3, ordering: .sequentiallyConsistent).exchanged { return false }
            quit()
            return true
        }

        /// Whether a new copy has claimed this end's handover (read from the file; main thread, at a quit).
        public var claimed: Bool {
            let n = pread(fd, claimBuffer, Self.readSize, 0)
            return n > 0 && Self.scan(claimBuffer, count: n).token != nil
        }

        /// Once the owner quit, `awaitEnd` returns only this long after it was woken: the caller ends the app itself (and
        /// `StallExit`'s cap, at 9.5 s, before this), so a quit never ends the app from here, before the quitting path has
        /// emptied the notes.
        public static let afterQuit: TimeInterval = 10

        /// What the backstop waits for, after it is woken at `woke` (`clockNanos`). Returns when the stuck copy may end:
        /// the copy that claimed says it is ready; the call never returned in `callWait`; no new copy was ready
        /// `readyWait` after the call returned; or nothing was begun `noteWait` after waking (the note hung, or there was
        /// no handover). Meanwhile it answers the first claim (`go`), unless the owner quit (`quit`, or its line in the
        /// file): then it answers nothing, and returns only `afterQuit` after waking. Polls every `poll` seconds. The
        /// deadlines are looked at before the file is; a read or write that hangs is `StallExit`'s hard cap's to end.
        public func awaitEnd(woke: UInt64, noteWait: TimeInterval, poll: useconds_t = 10_000) {
            var answered = false
            while true {
                let now = clockNanos()
                if quitting.load(ordering: .sequentiallyConsistent) {
                    if Self.past(woke, now, Self.afterQuit) { return }
                    usleep(poll)
                    continue
                }
                let begun = phase.load(ordering: .sequentiallyConsistent)
                switch begun {
                case 0, 5: if Self.past(woke, now, noteWait) { return }
                case 1: if Self.past(callStarted.load(ordering: .sequentiallyConsistent), now, HandoverRule.callWait) { return }
                case 2: if Self.past(callReturned.load(ordering: .sequentiallyConsistent), now, HandoverRule.readyWait) { return }
                default: return
                }
                // Only once this end's handover line is written (`begin` empties the file first): until then the file
                // still holds the last handover's lines, its `ready` among them.
                let n = begun == 1 || begun == 2 ? pread(fd, readBuffer, Self.readSize, 0) : 0
                if n > 0 {
                    let seen = Self.scan(readBuffer, count: n)
                    if seen.quit { usleep(poll); continue }
                    if seen.ready { return }
                    if let token = seen.token, !answered {
                        for i in 0..<16 { goLine[3 + i] = readBuffer[token + i] }
                        _ = write(fd, goLine, 20)
                        answered = true
                    }
                }
                usleep(poll)
            }
        }

        static func past(_ since: UInt64, _ now: UInt64, _ seconds: TimeInterval) -> Bool {
            now >= since && now - since >= UInt64(seconds * 1_000_000_000)
        }

        /// Reads the handover file's bytes without making anything: where the first claim's token starts, whether the
        /// copy that made that claim wrote `ready` (a `ready` naming any other pid, or before the claim, does not count),
        /// and whether a `quit` line is there.
        static func scan(_ b: UnsafePointer<UInt8>, count n: Int) -> (token: Int?, ready: Bool, quit: Bool) {
            var token: Int?, ready = false, quit = false
            var claimPID = 0..<0
            var start = 0
            while start < n {
                var end = start
                while end < n && b[end] != 0x0a { end += 1 }
                let len = end - start
                func starts(_ word: StaticString) -> Bool {
                    let w = word.utf8Start, c = word.utf8CodeUnitCount
                    guard len >= c else { return false }
                    for i in 0..<c where b[start + i] != w[i] { return false }
                    return true
                }
                if end < n {            // only whole lines
                    if token != nil, starts("ready "), end - (start + 6) == claimPID.count {
                        var same = true
                        for i in 0..<claimPID.count where b[start + 6 + i] != b[claimPID.lowerBound + i] { same = false }
                        if same { ready = true }
                    }
                    if len == 4 && starts("quit") { quit = true }
                    if token == nil && starts("claim ") {
                        // "claim <pid> <16 hex>": the token is the last 16 bytes, after a space.
                        if len >= 6 + 2 + 16, b[end - 17] == 0x20 {
                            var ok = true
                            for i in (end - 16)..<end { let c = b[i]; if !((c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66)) { ok = false } }
                            if ok { token = end - 16; claimPID = (start + 6)..<(end - 17) }
                        }
                    }
                }
                start = end + 1
            }
            return (token, ready, quit)
        }

        /// Decimal digits and a newline at `buffer` (room for them); returns how many bytes. No allocation.
        static func digits(_ value: Int, into buffer: UnsafeMutablePointer<UInt8>) -> Int {
            var v = max(value, 0), len = 0
            repeat { len += 1; v /= 10 } while v > 0
            v = max(value, 0)
            var i = len
            repeat { i -= 1; buffer[i] = UInt8(48 + v % 10); v /= 10 } while i > 0
            buffer[len] = 0x0a
            return len + 1
        }
    }

    /// The restart ledger's append side, the stuck copy's only: the handle opened at launch, the ledger's path to check
    /// it against, and room for an entry, all made at launch. At the stall it makes nothing.
    fileprivate final class LedgerAppender: @unchecked Sendable {
        private let fd: Int32
        private let path: UnsafeMutablePointer<CChar>
        private let line: UnsafeMutablePointer<UInt8>

        /// `fd` -1: nothing can be counted.
        init(fd: Int32, path: String) {
            self.fd = fd
            self.path = strdup(path)
            line = .allocate(capacity: Sender.room)
            line.initialize(repeating: 0, count: Sender.room)
        }

        /// Appends `now` (seconds, `Monotonic`). True only if it was written whole into the ledger that is at the path
        /// now: a launch since this one may have moved a new ledger over the one the handle points at, and an entry
        /// written there would count for nothing.
        func append(_ now: Int) -> Bool {
            guard fd >= 0 else { return false }
            var opened = stat(), named = stat()
            guard fstat(fd, &opened) == 0, stat(path, &named) == 0,
                  opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { return false }
            let n = Sender.digits(now, into: line)
            return write(fd, line, n) == n
        }
    }

    /// Asks Launch Services for a new copy of this app, without bringing it to the front. Called on the watchdog's
    /// thread while the main thread is stuck: `NSWorkspace.openApplication` hands the request to Launch Services and
    /// returns at once (1 ms in the virtual Mac, run 18, with the main thread blocked; the new copy started 26 ms
    /// later), and needs nothing from the main thread. If it ever blocks, the backstop ends the stuck copy after
    /// `callWait`. Only ever this app's own bundle.
    public static let openNewCopy: @Sendable () -> Void = {
        // Only from a Testing edition's own bundle: never from tests or any other host process.
        guard let id = Bundle.main.bundleIdentifier, id.hasSuffix(".testing"), Bundle.main.bundleURL.pathExtension == "app" else { return }
        let c = NSWorkspace.OpenConfiguration()
        c.createsNewApplicationInstance = true
        c.activates = false
        c.addsToRecentItems = false
        c.promptsUserIfNeeded = false
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: c, completionHandler: nil)
    }
}
