// SPDX-License-Identifier: Apache-2.0
// How the Testing edition starts again after its stall watchdog ends it, with no moment uncovered: the stuck copy asks
// Launch Services for a new copy of the app and keeps its own covers up, frozen, until the new copy says its covers are
// on screen; only then does it end (docs/TESTING-EDITION.md).
//
// Two small files in the app's own folder carry everything (the sandbox drops launch arguments):
//
// - The handover file (`handover.txt`), one line per step:
//     handover <pid> <t>    the stuck copy, at the end: a new copy may take over from it
//     limit <pid> <t>       the stuck copy, at the end: it has started again too often, so it ends without one
//     claim <pid> <token>   the new copy, at launch: it takes this handover (once only)
//     go <token>            the stuck copy, from its backstop thread: yes, that claim is answered by the copy that is stuck
//     ready <pid>           the new copy: every display is covered whole and on screen
//     quit                  ⌃⌥⌘Q during the stall: no copy goes on
//   `t` is seconds since the Mac started (`Monotonic`), not the wall clock, so setting the clock changes nothing.
// - The restart ledger (`restarts.txt`): the boot session it belongs to, then the time (`Monotonic`) of every start
//   again. A new boot starts it afresh. A new copy writes its own entry when it claims, before anything else.
//
// The limit is kept on disk: a new copy refuses a handover when the ledger already holds `limit` starts in the last
// `window` seconds, so even if every copy stalls, no more than `limit` start in that time. A handover line that is not
// fresh, or does not name a live copy of this app, is not taken; and a copy that claims one goes on only once the stuck
// copy answers its claim (`go`), which only a copy that is really stuck at its end does: a line written by hand cannot
// start a loop or a second copy beside a working one.
//
// The stuck copy's part is made at launch (the lines' fixed parts, the buffers, the open file), so its end makes nothing
// but what Launch Services makes, and takes no lock of the app's own. Its backstop thread ends it once the new copy is
// ready, or `readyWait` after the call to Launch Services returned without one, or `callWait` after that call began if
// it never returned: as before this, the covers then go with it.
import AppKit
import Darwin
import Foundation
import Synchronization

/// Seconds since the Mac started, counting sleep: the clock the handover and the restart ledger use. Setting the date
/// and time does not move it.
public enum Monotonic {
    public static func now() -> Int { Int(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000_000) }
    public static func nanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) }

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
}

/// One line of the handover file.
public enum HandoverLine: Equatable, Sendable {
    case handover(pid: Int32, at: Int)
    case limit(pid: Int32, at: Int)
    case claim(pid: Int32, token: String)
    case go(token: String)
    case ready(pid: Int32)
    case quit

    public var text: String {
        switch self {
        case let .handover(pid, at): return "handover \(pid) \(at)\n"
        case let .limit(pid, at): return "limit \(pid) \(at)\n"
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
    /// The times in `text` (seconds, `Monotonic`), if it belongs to this boot; none otherwise.
    public static func times(_ text: String, boot: String) -> [Int] {
        let lines = text.split(separator: "\n").map(String.init)
        guard let first = lines.first, first == "boot " + boot else { return [] }
        return lines.dropFirst().compactMap { Int($0) }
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
    /// since, and the ledger allows one more start again. Returns the stuck copy's pid.
    public static func mayClaim(_ lines: [HandoverLine], running: [Int32], ledger: [Int], now: Int) -> Int32? {
        guard case let .handover(pid, at)? = lines.first, running.contains(pid), now - at >= 0, now - at <= HandoverRule.fresh,
              lines.count == 1, HandoverRule.allowed(ledger, now: now) else { return nil }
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

    /// The ledger's times for this boot.
    public static func ledger(in folder: URL, boot: String) -> [Int] {
        guard let data = FileManager.default.contents(atPath: url(ledgerName, in: folder).path) else { return [] }
        return RestartLedger.times(String(decoding: data.prefix(4096), as: UTF8.self), boot: boot)
    }

    static func writeLedger(_ times: [Int], in folder: URL, boot: String) {
        let fd = Darwin.open(url(ledgerName, in: folder).path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let bytes = Array(RestartLedger.text(boot: boot, times: times).utf8)
        _ = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) }
        close(fd)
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

        /// At launch, with another copy of this app running (`running`, its pids): takes the handover if `mayClaim`
        /// allows it, under a lock on the file so two new copies cannot both take it, and writes this start into the
        /// ledger first. Nil when there is nothing to take.
        public static func take(in folder: URL, running: [Int32], pid: Int32 = getpid(), now: Int = Monotonic.now(),
                                boot: String = Monotonic.bootID()) -> Claim? {
            guard !running.isEmpty, let fd = Handover.open(in: folder) else { return nil }
            guard flock(fd, LOCK_EX) == 0 else { close(fd); return nil }
            defer { flock(fd, LOCK_UN) }
            let ledger = Handover.ledger(in: folder, boot: boot)
            guard let stuck = mayClaim(HandoverLine.parse(Handover.read(fd)), running: running, ledger: ledger, now: now) else {
                close(fd); return nil
            }
            let recent = HandoverRule.recent(ledger, now: now) + [now]
            Handover.writeLedger(recent, in: folder, boot: boot)
            let token = Handover.newToken()
            Handover.append(fd, .claim(pid: pid, token: token))
            return Claim(fd: fd, token: token, stuckPID: stuck, pid: pid, times: recent.count)
        }

        /// The stuck copy's answer: `.go` once it answered this claim, `.quit` if its owner quit during the stall, nil
        /// if neither came in `timeout` seconds (then this copy is a second copy, and does not go on).
        public func awaitGo(timeout: TimeInterval = HandoverRule.goWait, poll: TimeInterval = 0.02) -> HandoverLine? {
            let end = Date().addingTimeInterval(timeout)
            repeat {
                let lines = HandoverLine.parse(Handover.read(fd))
                if lines.contains(.quit) { return .quit }
                if lines.contains(.go(token: token)) { return .go(token: token) }
                Thread.sleep(forTimeInterval: poll)
            } while Date() < end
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
    /// backstop's thread; `quit` on the quit key's thread. None of them makes anything or takes a lock of the app's own:
    /// they fill digits into memory made here, write with plain `write` calls, and read with `pread`.
    public final class Sender: @unchecked Sendable {
        /// What `begin` did.
        public enum Began: Equatable, Sendable { case handingOver, limitReached, notAllowed }

        private let fd: Int32
        /// The ledger's times at launch (this boot), this copy's own start again among them if it was one.
        private let earlier: UnsafeMutablePointer<Int>
        private let earlierCount: Int
        /// "handover <pid> " and "limit <pid> ", then room for the time and a newline.
        private let handoverLine: UnsafeMutablePointer<UInt8>, handoverPrefix: Int
        private let limitLine: UnsafeMutablePointer<UInt8>, limitPrefix: Int
        private static let room = 64
        /// "go " then a claim's token and a newline.
        private let goLine: UnsafeMutablePointer<UInt8>
        /// What `awaitEnd` reads the file into.
        private let readBuffer: UnsafeMutablePointer<UInt8>
        private static let readSize = 4096
        private let open: @Sendable () -> Void
        private let clockNanos: @Sendable () -> UInt64
        /// 0 not begun, 1 calling Launch Services, 2 the call returned, 3 not handing over.
        private let phase = Atomic<Int>(0)
        private let callStarted = Atomic<UInt64>(0)
        private let callReturned = Atomic<UInt64>(0)
        private let quitting = Atomic<Bool>(false)

        /// `folder`: the app's own folder. `open` asks Launch Services for a new copy of this app (`Handover.openNewCopy`;
        /// a stand-in in tests).
        public init?(folder: URL, pid: Int32 = getpid(), ledger: [Int], open: @escaping @Sendable () -> Void = Handover.openNewCopy,
                     clockNanos: @escaping @Sendable () -> UInt64 = { Monotonic.nanos() }) {
            guard let fd = Handover.open(in: folder) else { return nil }
            self.fd = fd
            let kept = Array(ledger.suffix(HandoverRule.limit * 4))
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
            goLine = .allocate(capacity: 3 + 16 + 1)
            goLine.initialize(repeating: 0, count: 20)
            goLine[0] = 0x67; goLine[1] = 0x6f; goLine[2] = 0x20; goLine[19] = 0x0a      // "go " ... "\n"
            readBuffer = .allocate(capacity: Self.readSize)
            readBuffer.initialize(repeating: 0, count: Self.readSize)
            self.open = open
            self.clockNanos = clockNanos
        }

        /// The end, on the watchdog's thread: past the limit, a `limit` line and nothing more; otherwise a `handover`
        /// line and the call to Launch Services. `allowed` false (quit, log out, shut down): nothing is written.
        public func begin(now: Int, allowed: Bool) -> Began {
            guard allowed, !quitting.load(ordering: .sequentiallyConsistent) else { phase.store(3, ordering: .sequentiallyConsistent); return .notAllowed }
            var recent = 0
            for i in 0..<earlierCount where earlier[i] > now - HandoverRule.window { recent += 1 }
            _ = ftruncate(fd, 0)
            if recent >= HandoverRule.limit {
                phase.store(3, ordering: .sequentiallyConsistent)
                let n = Self.digits(now, into: limitLine + limitPrefix)
                _ = write(fd, limitLine, limitPrefix + n)
                return .limitReached
            }
            let n = Self.digits(now, into: handoverLine + handoverPrefix)
            _ = write(fd, handoverLine, handoverPrefix + n)
            callStarted.store(clockNanos(), ordering: .sequentiallyConsistent)
            phase.store(1, ordering: .sequentiallyConsistent)
            open()
            callReturned.store(clockNanos(), ordering: .sequentiallyConsistent)
            phase.store(2, ordering: .sequentiallyConsistent)
            return .handingOver
        }

        /// The quit key during the stall: a `quit` line, so no new copy goes on. Then the caller ends the app.
        public func quit() {
            quitting.store(true, ordering: .sequentiallyConsistent)
            var q: (UInt8, UInt8, UInt8, UInt8, UInt8) = (0x71, 0x75, 0x69, 0x74, 0x0a)    // "quit\n"
            _ = withUnsafeBytes(of: &q) { write(fd, $0.baseAddress!, 5) }
        }

        /// What the backstop waits for, after it is woken at `woke` (`clockNanos`). Returns when the stuck copy may end:
        /// the new copy is ready; the call never returned in `callWait`; no new copy was ready `readyWait` after the call
        /// returned; nothing was begun `noteWait` after waking (the note hung, or there was no handover); or the owner
        /// quit. Meanwhile it answers the first claim (`go`). Polls every `poll` seconds.
        public func awaitEnd(woke: UInt64, noteWait: TimeInterval, poll: useconds_t = 10_000) {
            var answered = false
            while true {
                if quitting.load(ordering: .sequentiallyConsistent) { return }
                // Only once this end's handover line is written (`begin` empties the file first): until then the file
                // still holds the last handover's lines, its `ready` among them.
                let begun = phase.load(ordering: .sequentiallyConsistent)
                let n = begun == 1 || begun == 2 ? pread(fd, readBuffer, Self.readSize, 0) : 0
                if n > 0 {
                    let seen = Self.scan(readBuffer, count: n)
                    if seen.ready || seen.quit { return }
                    if let token = seen.token, !answered {
                        for i in 0..<16 { goLine[3 + i] = readBuffer[token + i] }
                        _ = write(fd, goLine, 20)
                        answered = true
                    }
                }
                let now = clockNanos()
                switch phase.load(ordering: .sequentiallyConsistent) {
                case 0: if Self.past(woke, now, noteWait) { return }
                case 1: if Self.past(callStarted.load(ordering: .sequentiallyConsistent), now, HandoverRule.callWait) { return }
                case 2: if Self.past(callReturned.load(ordering: .sequentiallyConsistent), now, HandoverRule.readyWait) { return }
                default: return
                }
                usleep(poll)
            }
        }

        static func past(_ since: UInt64, _ now: UInt64, _ seconds: TimeInterval) -> Bool {
            now >= since && now - since >= UInt64(seconds * 1_000_000_000)
        }

        /// Reads the handover file's bytes without making anything: where the first claim's token starts, and whether a
        /// `ready` or `quit` line is there.
        static func scan(_ b: UnsafePointer<UInt8>, count n: Int) -> (token: Int?, ready: Bool, quit: Bool) {
            var token: Int?, ready = false, quit = false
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
                    if starts("ready ") { ready = true }
                    if len == 4 && starts("quit") { quit = true }
                    if token == nil && starts("claim ") {
                        // "claim <pid> <16 hex>": the token is the last 16 bytes, after a space.
                        if len >= 6 + 2 + 16, b[end - 17] == 0x20 {
                            var ok = true
                            for i in (end - 16)..<end { let c = b[i]; if !((c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66)) { ok = false } }
                            if ok { token = end - 16 }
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
