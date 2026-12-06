// SPDX-License-Identifier: Apache-2.0
// The two small files the Testing edition writes itself, in its own folder, so the next launch can say how the last run
// ended. Nothing from the screen. "Remove SafeSight Mac Testing" clears the folder (Removal).
// tools/testing_edition_scan.py allows writing, making the folder and removing only in this file.
//
// - The stall note (`ended-itself.txt`): when the stall watchdog ends the app, the time. Read once at the next launch
//   and removed.
// - The running note (`running.txt`): "running <pid> <seconds since 1970>" (and " came-back <n>" for a copy that took
//   over after a stall, Handover), written at launch, before anything can go
//   wrong, and emptied when the owner quits (the menu, the repair card, ⌃⌥⌘Q, Remove, macOS quitting it at log out). A
//   launch that finds it still holding a line knows the last run ended without being quit: the stall note tells it the
//   watchdog ended it; with no stall note, it closed some other way (a crash, a force quit, a write that never finished).
//
// Both are read at launch before either is written again (`atLaunch`), so nothing the last run left is lost unread.
//
// The end must be certain: the files are opened at launch, and at the end only the seconds since 1970 are written into
// the stall note with one `pwrite`, nothing from Foundation, no allocation and no lock (`Pen.leave`); emptying the
// running note is one `ftruncate` (`Running.Mark.clear`). `StallExit` starts a backstop thread at launch that, once
// woken at the end, finishes the end on its own even if that write never returns.
import Darwin
import Foundation
import Synchronization
import SafeSightMacCore

public enum StallNote {
    public static let fileName = TestingIdentifiers.stallNoteFile
    public static let runningFileName = TestingIdentifiers.runningFile

    /// The app's own folder: Application Support/<product name> (inside the container when sandboxed).
    public static func folder() -> URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent(AppText.productName, isDirectory: true)
    }

    /// At launch: the time the last run ended itself, if it did; the file is removed. An empty file (a run that ended
    /// some other way) says nothing.
    public static func take(in folder: URL = folder(), now: Date = Date()) -> Date? {
        let url = folder.appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        try? FileManager.default.removeItem(at: url)
        let text = String(decoding: data.prefix(32), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Only a plausible time: after 2020, and not more than a day ahead. A write cut off part-way leaves too few digits.
        guard let seconds = Int(text), plausible(seconds, now: now) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    static func plausible(_ seconds: Int, now: Date) -> Bool {
        seconds > 1_600_000_000 && TimeInterval(seconds) <= now.timeIntervalSince1970 + 86_400
    }

    /// At launch, after `take`: the file opened (empty) for the end. Nil if it cannot be opened; the app then ends
    /// without a note.
    public static func open(in folder: URL = folder()) -> Pen? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = Darwin.open(folder.appendingPathComponent(fileName).path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        return fd >= 0 ? Pen(fd: fd) : nil
    }

    /// The open note. `leave` writes the seconds since 1970 and a newline with one `pwrite`: no Foundation, no
    /// allocation, no lock, so a stuck main thread holding one cannot stop it.
    public struct Pen: Sendable {
        let fd: Int32
        /// Empties the note (one `ftruncate`): the owner chose this end after all.
        public func clear() { _ = ftruncate(fd, 0) }
        public func leave(at seconds: Int = time(nil)) {
            var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                         UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
                (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &digits) { buf in
                var n = max(seconds, 0), i = buf.count - 1
                buf[i] = 10                                    // newline
                repeat { i -= 1; buf[i] = UInt8(48 + n % 10); n /= 10 } while n > 0 && i > 0
                _ = pwrite(fd, buf.baseAddress! + i, buf.count - i, 0)
            }
        }
    }

    /// The running note's line.
    public struct Running: Equatable, Sendable {
        public var pid: Int32
        /// When the run started, in seconds since 1970.
        public var since: Int
        /// How many times the app had started again by itself after a stall, in the window, when this run began: 0 for
        /// a launch by its owner.
        public var cameBack: Int
        public init(pid: Int32, since: Int, cameBack: Int = 0) { self.pid = pid; self.since = since; self.cameBack = cameBack }

        /// "running <pid> <since>", then " came-back <n>" for a run that started again by itself.
        public var line: String { "running \(pid) \(since)" + (cameBack > 0 ? " came-back \(cameBack)" : "") + "\n" }

        /// The line read back. Nil for an empty file or anything else. Words after the start time are ignored, so a
        /// later build can add to the line without an older one losing what it can read.
        public static func parse(_ text: String, now: Date = Date()) -> Running? {
            let w = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard w.count >= 3, w[0] == "running", let pid = Int32(w[1]), pid > 0, let since = Int(w[2]),
                  StallNote.plausible(since, now: now) else { return nil }
            var back = 0
            if w.count >= 5, w[3] == "came-back", let n = Int(w[4]), n > 0, n <= 100 { back = n }
            return Running(pid: pid, since: since, cameBack: back)
        }

        /// The open running note. `clear` empties it with one `ftruncate`: no allocation, no lock.
        public struct Mark: Sendable {
            let fd: Int32
            public func clear() { _ = ftruncate(fd, 0) }
            /// Closes the note, which lets its lock go (tests, which start several runs in one process).
            func close() { _ = Darwin.close(fd) }
            /// Lets the note's lock go, the note kept open and as it is: at a stall, just before a new copy is asked for,
            /// so the new copy can take the note over (one `flock`: no allocation).
            public func release() { _ = flock(fd, LOCK_UN) }
        }
    }

    /// At launch: the running note opened and locked for this run (`O_EXLOCK`, not waiting: `O_NONBLOCK`). The lock is
    /// held until the app ends, so a second launch racing this one can neither read this run's notes as its own nor
    /// write over them. Nil if it cannot be opened or another launch holds it.
    static func lockRunning(in folder: URL) -> Int32? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = Darwin.open(folder.appendingPathComponent(runningFileName).path,
                             O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        return fd >= 0 ? fd : nil
    }

    /// Empties the running note without taking its lock: a new copy that claimed a handover and then saw that the owner
    /// quit during the stall (`quit`), before it took the note over. The owner chose this end.
    public static func clearRunning(in folder: URL = folder()) {
        let fd = Darwin.open(folder.appendingPathComponent(runningFileName).path, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = ftruncate(fd, 0)
        close(fd)
    }

    /// What the last run left in the running note, read from the locked file.
    static func readRunning(_ fd: Int32, now: Date) -> Running? {
        var data = [UInt8](repeating: 0, count: 512)
        let n = pread(fd, &data, data.count, 0)
        return n > 0 ? Running.parse(String(decoding: data.prefix(n), as: UTF8.self), now: now) : nil
    }

    /// This run's line written over the last one in the locked file, which is kept open to empty it at a quit.
    static func markRunning(_ r: Running, fd: Int32) -> Running.Mark {
        _ = ftruncate(fd, 0)
        let bytes = Array(r.line.utf8)
        _ = bytes.withUnsafeBytes { pwrite(fd, $0.baseAddress!, $0.count, 0) }
        return Running.Mark(fd: fd)
    }

    /// Everything at launch, in the one safe order, under the running note's lock: the last run's notes read first, then
    /// this run's opened (the stall note emptied, the running note written). A launch that cannot take the lock (another
    /// launch has it) reads and writes nothing: it reports nothing and leaves no note.
    /// `cameBack`: for a copy that took over after a stall (Handover), the starts again in the window, this one
    /// included; then the stall note is the stuck copy's, and this run says it came back. The stuck copy lets the
    /// running note's lock go before it asks for the new copy (`Running.Mark.release`), so the new copy can take it.
    public static func atLaunch(cameBack: Int = 0, pid: Int32 = getpid(), in folder: URL = folder(), now: Date = Date())
        -> (last: LastRun?, pen: Pen?, mark: Running.Mark?) {
        guard let fd = lockRunning(in: folder) else { return (nil, nil, nil) }
        let note = take(in: folder, now: now)
        let running = readRunning(fd, now: now)
        let last = cameBack > 0 ? LastRun.cameBack(at: note ?? now, times: cameBack)
                                : LastRun.from(note: note, running: running, handover: Handover.leftover(in: folder))
        let pen = open(in: folder)
        let mark = markRunning(Running(pid: pid, since: Int(now.timeIntervalSince1970), cameBack: cameBack), fd: fd)
        return (last, pen, mark)
    }
}

/// How the last run ended, when it was not quit by its owner: said once in the lab log, and in the menu and the
/// report for the whole of this run.
public enum LastRun: Equatable, Sendable {
    /// This run: the last one stopped responding at this time and this one took over from it, its covers kept up
    /// meanwhile. `times`: the starts again in the window, this one included.
    case cameBack(at: Date, times: Int)
    /// It stopped responding and ended itself at this time (the stall note). `since`: when that run started, from its
    /// running note. `tried`: it asked for a new copy, but none took over in time.
    case endedItself(at: Date, since: Date?, tried: Bool)
    /// It stopped responding at this time after starting again `times` times in the window, so it stayed ended.
    case stayedClosed(at: Date, times: Int)
    /// It stopped responding at this time and could not count this start in the restart ledger, so it stayed ended.
    case notCounted(at: Date, since: Date?)
    /// It ended without being quit, and without the stall note: it had been running since this time. `cameBack`: that
    /// run had itself started again by itself after a stall (the starts in the window then), or 0.
    case closedUnexpectedly(since: Date, cameBack: Int)

    /// `note`: the stall note's time. `running`: the running note's line. `handover`: what the handover file holds
    /// (how the stall's end went); it counts only if it names the run the running note names. Each keeps what its note
    /// said.
    public static func from(note: Date?, running: StallNote.Running?, handover: [HandoverLine] = []) -> LastRun? {
        let since = running.map { Date(timeIntervalSince1970: TimeInterval($0.since)) }
        if let note {
            let run = running?.pid
            switch handover.first {
            case let .limit(p, _)? where p == run: return .stayedClosed(at: note, times: HandoverRule.limit)
            case let .nocount(p, _)? where p == run: return .notCounted(at: note, since: since)
            case let .handover(p, _)? where p == run: return .endedItself(at: note, since: since, tried: true)
            default: return .endedItself(at: note, since: since, tried: false)
            }
        }
        if let since { return .closedUnexpectedly(since: since, cameBack: running?.cameBack ?? 0) }
        return nil
    }

    /// The menu's line, with times as `format` writes them.
    public func menuText(_ format: (Date) -> String) -> String {
        switch self {
        case let .cameBack(at, _): return AppText.testingCameBack(at: format(at))
        case let .endedItself(at, _, tried):
            return tried ? AppText.testingEndedItselfTried(at: format(at)) : AppText.testingEndedItself(at: format(at))
        case let .stayedClosed(at, times):
            return AppText.testingStayedClosed(at: format(at), times: times, minutes: HandoverRule.window / 60)
        case let .notCounted(at, _): return AppText.testingNotCounted(at: format(at))
        case let .closedUnexpectedly(since, back):
            return back > 0 ? AppText.testingClosedUnexpectedlyAfterComingBack(since: format(since))
                            : AppText.testingClosedUnexpectedly(since: format(since))
        }
    }

    /// The report's line (and the lab log's).
    public var reportText: String {
        let iso = ISO8601DateFormatter()
        let minutes = HandoverRule.window / 60
        switch self {
        case let .cameBack(at, times):
            return "stopped responding at \(iso.string(from: at)) and started again by itself, covers kept up (\(times) in \(minutes) minutes)"
        case let .endedItself(at, since, tried):
            return "ended itself at \(iso.string(from: at)) after it stopped responding"
                + (tried ? "; no new copy was ready in time" : "")
                + (since.map { " (running since \(iso.string(from: $0)))" } ?? "")
        case let .stayedClosed(at, times):
            return "stopped responding at \(iso.string(from: at)) and stayed closed after starting again \(times) times in \(minutes) minutes"
        case let .notCounted(at, since):
            return "stopped responding at \(iso.string(from: at)) and stayed closed: its restarts could not be counted"
                + (since.map { " (running since \(iso.string(from: $0)))" } ?? "")
        case let .closedUnexpectedly(since, back):
            return "closed without being quit (running since \(iso.string(from: since))"
                + (back > 0 ? ", after starting again by itself" : "") + ")"
        }
    }
}

/// How the watchdog ends the app. Made at launch: the backstop's thread is started then and waits. At the end, `end`
/// only wakes it (a semaphore signal: nothing is made, nothing allocated), leaves the note with one `pwrite`, then
/// either hands over (`handover` returns true: a new copy is on its way, and the backstop ends this one when `awaitEnd`
/// returns, with the covers up until then) or ends the app. If leaving the note hangs (a stalled disk), the backstop ends
/// it `after` seconds later. Whichever comes first finishes, once. Nothing on the end path waits for a lock the
/// stuck main thread could hold. Until it finishes, the covers stay on screen as they were.
public final class StallExit: @unchecked Sendable {
    /// Long enough for a note to reach a slow disk, short enough that a stuck write does not hold the end up for long.
    /// The covers stay up meanwhile.
    public static let backstop: TimeInterval = 2
    /// However the end goes, the app has ended this long after it began: the handover's own waits come to under 9 s at
    /// most (`backstop`, then `HandoverRule.callWait` and `readyWait`), and anything that hangs on the disk is ended here.
    public static let hardCap: TimeInterval = 9.5
    /// The quit key during a stall ends the app this long after it was seen, whatever its writes do.
    public static let quitCap: TimeInterval = 0.3
    private let gate = DispatchSemaphore(value: 0)
    /// The cap's thread: made at launch, it waits; once woken it does no I/O at all, only looks at the clock.
    private let capGate = DispatchSemaphore(value: 0)
    private let capArmed = Atomic<Bool>(false)
    private let capDeadline = Atomic<UInt64>(UInt64.max)
    private let cap: TimeInterval
    private let leave: @Sendable () -> Void
    private let exit: @Sendable () -> Void
    private let finished = Atomic<Bool>(false)
    private let begun = Atomic<Bool>(false)
    private let handover: (@Sendable () -> Bool)?

    /// `exit` ends the app; it runs once, and must do no I/O. `startThread` starts a thread running its block (a
    /// stand-in in tests); it is used here, at launch, only: first for the cap's thread, then for the backstop's.
    public init(leave: @escaping @Sendable () -> Void, exit: @escaping @Sendable () -> Void, after: TimeInterval = backstop,
                cap: TimeInterval = hardCap,
                handover: (@Sendable () -> Bool)? = nil, awaitEnd: (@Sendable (_ woke: UInt64) -> Void)? = nil,
                startThread: (@escaping @Sendable () -> Void) -> Void = { block in
                    let t = Thread(block: block)
                    t.qualityOfService = .userInteractive
                    t.start()
                }) {
        self.leave = leave
        self.exit = exit
        self.handover = handover
        self.cap = cap
        let gate = gate, capGate = capGate
        let micros = useconds_t(max(0, after) * 1_000_000)
        startThread { [self] in
            capGate.wait()
            while Monotonic.nanos() < self.capDeadline.load(ordering: .sequentiallyConsistent) { usleep(5_000) }
            finish()
        }
        startThread { [self] in
            gate.wait()
            if let awaitEnd { awaitEnd(Monotonic.nanos()) } else { usleep(micros) }
            finish()
        }
    }

    /// The end: wake the backstop, leave the note, finish.
    /// Once only; later calls (the watchdog looks again every second) do nothing.
    public func end() {
        guard !begun.exchange(true, ordering: .sequentiallyConsistent) else { return }
        endWithin(cap)
        gate.signal()
        leave()
        if let handover, handover() { return }
        finish()
    }

    /// Ends the app now, whatever is under way (the quit key during a stall).
    public func endNow() { finish() }

    /// The app ends no later than `seconds` from now: the cap's thread is woken (if it was not already) with the
    /// earlier of its deadlines. Any thread; makes nothing.
    public func endWithin(_ seconds: TimeInterval) {
        let due = Monotonic.nanos() + UInt64(max(0, seconds) * 1_000_000_000)
        var current = capDeadline.load(ordering: .sequentiallyConsistent)
        while due < current {
            let (done, now) = capDeadline.compareExchange(expected: current, desired: due, ordering: .sequentiallyConsistent)
            if done { break }
            current = now
        }
        if !capArmed.exchange(true, ordering: .sequentiallyConsistent) { capGate.signal() }
    }

    private func finish() {
        guard !finished.exchange(true, ordering: .sequentiallyConsistent) else { return }
        exit()
    }
}

/// Set once the owner quits; shared with the watchdog thread's handover check.
final class QuitFlag: Sendable { let value = Atomic<Bool>(false) }

/// How a run of the Testing edition ends, made at launch, and how the last one did. The app calls `stalled` from the
/// stall watchdog, `quitting` first thing on every way its owner quits, and `quitKey` when ⌃⌥⌘Q is down during a
/// stall (QuitKeyWatch).
public final class RunEnding: @unchecked Sendable {
    /// How the last run ended, when its owner did not quit it; for a copy that took over, that it came back.
    public private(set) var lastRun: LastRun?
    private let mark: StallNote.Running.Mark?
    private let pen: StallNote.Pen?
    private let sender: Handover.Sender?
    private let stoodDown = QuitFlag()
    private var ending: StallExit!

    /// At launch, before the watchdog starts. `claim`: the handover this copy took (Handover.Claim), if it took over
    /// from a stuck copy. `sessionEnding`: whether log out, restart or shut down has begun (SessionEnd). The rest are
    /// stand-ins in tests: `end` ends the app, `clock` gives seconds since 1970, `leave` writes the stall note, `open`
    /// asks for a new copy, `monotonic` gives `Monotonic.now()`.
    public init(folder: URL = StallNote.folder(), pid: Int32 = getpid(), now: Date = Date(), claimed: Int = 0,
                boot: String = Monotonic.bootID(),
                sessionEnding: @escaping @Sendable () -> Bool = { false },
                end: @escaping @Sendable () -> Void = { _exit(0) },
                clock: @escaping @Sendable () -> Int = { time(nil) },
                monotonic: @escaping @Sendable () -> Int = { Monotonic.now() },
                leave: (@Sendable (StallNote.Pen?, Int) -> Void)? = nil,
                open: @escaping @Sendable () -> Void = Handover.openNewCopy,
                after: TimeInterval = StallExit.backstop,
                cap: TimeInterval = StallExit.hardCap,
                startThread: ((@escaping @Sendable () -> Void) -> Void)? = nil) {
        // Read before anything is written again; then this run's notes (StallNote.atLaunch).
        let notes = StallNote.atLaunch(cameBack: claimed, pid: pid, in: folder, now: now)
        lastRun = notes.last
        mark = notes.mark
        let pen = notes.pen
        self.pen = pen
        let sender = Handover.Sender(folder: folder, pid: pid, boot: boot, now: monotonic(), open: open)
        self.sender = sender
        let jot = leave ?? { pen, t in pen?.leave(at: t) }
        let leaveNote: @Sendable () -> Void = { jot(pen, clock()) }
        let down = stoodDown
        let held = notes.mark
        // The running note's lock goes just before the call, once a new copy is really asked for, so it can take the note
        // over (it reads and writes it at launch).
        // Handing over, or the owner quit while it was being decided: either way the stall's side does not end the app
        // now (the backstop does, or the quitting path once the notes are emptied; the cap backs both up).
        let handover: (@Sendable () -> Bool)? = sender.map { s -> @Sendable () -> Bool in {
            let began = s.begin(now: monotonic(), allowed: !down.value.load(ordering: .sequentiallyConsistent) && !sessionEnding(),
                                handingOver: { held?.release() })
            return began == .handingOver || began == .stoodDown
        } }
        let awaitEnd: (@Sendable (UInt64) -> Void)? = sender.map { s -> @Sendable (UInt64) -> Void in { woke in s.awaitEnd(woke: woke, noteWait: after) } }
        if let startThread {
            ending = StallExit(leave: leaveNote, exit: end, after: after, cap: cap, handover: handover, awaitEnd: awaitEnd,
                               startThread: startThread)
        } else {
            ending = StallExit(leave: leaveNote, exit: end, after: after, cap: cap, handover: handover, awaitEnd: awaitEnd)
        }
    }

    /// The stall watchdog's end: the stall note left, then a new copy asked for (its covers kept up until it is ready)
    /// or the app ended. Watchdog thread; makes nothing but what Launch Services makes, and takes no lock of the app's.
    public func stalled() { ending.end() }

    /// The owner is quitting: from now on a stall ends the app without a new copy, and the next launch says nothing
    /// about this run. Any thread. Before a stall's end began, the running note is emptied. Once one has (the main
    /// thread came back during the handover): a `quit` line, so a new copy that claimed it ends and none can claim it
    /// any more, and the stall note is emptied; the running note is emptied only if no new copy claimed the handover,
    /// since one that did has taken the note over (it empties it when it sees `quit`).
    public func quitting() {
        stoodDown.value.store(true, ordering: .sequentiallyConsistent)
        guard let s = sender, s.standDown() else { mark?.clear(); return }
        pen?.clear()
        if !s.claimed { mark?.clear() }
    }

    /// ⌃⌥⌘Q while the main thread is stuck: a quit like any other (`quitting`); the stall note is emptied, as the owner
    /// chose this end. The app ends `StallExit.quitCap` after this at the latest, even if a write hangs, and at once
    /// after the writes. Any thread but the main one.
    public func quitKey() {
        ending.endWithin(StallExit.quitCap)
        quitting()
        pen?.clear()
        ending.endNow()
    }

    /// A terminate signal (TerminateWatch), at any time: no new copy from now on, a `quit` line if a stall's end has
    /// begun (so a new copy that claimed it ends), then the app ends, at once as SIGTERM always ended it. Who sent it is
    /// not known, so the notes are left as they are: the next launch says how this run ended, as it did before. Ends
    /// within `StallExit.quitCap` even if the write hangs. Any thread but the main one.
    public func terminated() {
        ending.endWithin(StallExit.quitCap)
        stoodDown.value.store(true, ordering: .sequentiallyConsistent)
        _ = sender?.standDown()
        ending.endNow()
    }

    /// The copy that took over found the stuck copy already ended when it said it was ready (its covers came down before
    /// these were up): the next launch's words, and this run's, say it did not keep them up. Main thread.
    public func cameBackLate() {
        if case let .cameBack(at, _)? = lastRun { lastRun = .endedItself(at: at, since: nil, tried: true) }
    }

    /// Tests only: as if this run's process ended (its running note closed, which lets the note's lock go).
    func processEnded() { mark?.close() }
}
