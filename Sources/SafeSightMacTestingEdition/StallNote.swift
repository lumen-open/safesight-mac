// SPDX-License-Identifier: Apache-2.0
// The two small files the Testing edition writes itself, in its own folder, so the next launch can say how the last run
// ended. Nothing from the screen. "Remove SafeSight Mac Testing" clears the folder (Removal).
// tools/testing_edition_scan.py allows writing, making the folder and removing only in this file.
//
// - The stall note (`ended-itself.txt`): when the stall watchdog ends the app, the time. Read once at the next launch
//   and removed.
// - The running note (`running.txt`): "running <pid> <seconds since 1970>", written at launch, before anything can go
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
        public init(pid: Int32, since: Int) { self.pid = pid; self.since = since }

        /// "running <pid> <since>".
        public var line: String { "running \(pid) \(since)\n" }

        /// The line read back. Nil for an empty file or anything else. Words after the start time are ignored, so a
        /// later build can add to the line without an older one losing what it can read.
        public static func parse(_ text: String, now: Date = Date()) -> Running? {
            let w = text.split(whereSeparator: \.isWhitespace).map(String.init)
            guard w.count >= 3, w[0] == "running", let pid = Int32(w[1]), pid > 0, let since = Int(w[2]),
                  StallNote.plausible(since, now: now) else { return nil }
            return Running(pid: pid, since: since)
        }

        /// The open running note. `clear` empties it with one `ftruncate`: no allocation, no lock.
        public struct Mark: Sendable {
            let fd: Int32
            public func clear() { _ = ftruncate(fd, 0) }
            /// Closes the note, which lets its lock go (tests, which start several runs in one process).
            func close() { _ = Darwin.close(fd) }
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
    public static func atLaunch(pid: Int32 = getpid(), in folder: URL = folder(), now: Date = Date())
        -> (last: LastRun?, pen: Pen?, mark: Running.Mark?) {
        guard let fd = lockRunning(in: folder) else { return (nil, nil, nil) }
        let note = take(in: folder, now: now)
        let running = readRunning(fd, now: now)
        let last = LastRun.from(note: note, running: running)
        let pen = open(in: folder)
        let mark = markRunning(Running(pid: pid, since: Int(now.timeIntervalSince1970)), fd: fd)
        return (last, pen, mark)
    }
}

/// How the last run ended, when it was not quit by its owner: said once in the lab log, and in the menu and the
/// report for the whole of this run.
public enum LastRun: Equatable, Sendable {
    /// It stopped responding and ended itself at this time (the stall note). `since`: when that run started, from its
    /// running note, if it was read.
    case endedItself(at: Date, since: Date?)
    /// It ended without being quit, and without the stall note: it had been running since this time.
    case closedUnexpectedly(since: Date)

    /// `note`: the stall note's time. `running`: the running note's line. Each keeps what its note said.
    public static func from(note: Date?, running: StallNote.Running?) -> LastRun? {
        let since = running.map { Date(timeIntervalSince1970: TimeInterval($0.since)) }
        if let note { return .endedItself(at: note, since: since) }
        if let since { return .closedUnexpectedly(since: since) }
        return nil
    }

    /// The menu's line, with times as `format` writes them.
    public func menuText(_ format: (Date) -> String) -> String {
        switch self {
        case let .endedItself(at, _): return AppText.testingEndedItself(at: format(at))
        case let .closedUnexpectedly(since): return AppText.testingClosedUnexpectedly(since: format(since))
        }
    }

    /// The report's line (and the lab log's).
    public var reportText: String {
        let iso = ISO8601DateFormatter()
        switch self {
        case let .endedItself(at, since):
            return "ended itself at \(iso.string(from: at)) after it stopped responding" + (since.map { " (running since \(iso.string(from: $0)))" } ?? "")
        case let .closedUnexpectedly(since): return "closed without being quit (running since \(iso.string(from: since)))"
        }
    }
}

/// How the watchdog ends the app. Made at launch: the backstop's thread is started then and waits. At the end, `end`
/// only wakes it (a semaphore signal: nothing is made, nothing allocated), leaves the note with one `pwrite`, and
/// ends the app. If leaving the note hangs (a stalled disk), the backstop ends it `after` seconds later. Whichever comes first finishes, once. Nothing on the end path waits for a lock the
/// stuck main thread could hold. Until it finishes, the covers stay on screen as they were.
public final class StallExit: @unchecked Sendable {
    /// Long enough for a note to reach a slow disk, short enough that a stuck write does not hold the end up for long.
    /// The covers stay up meanwhile.
    public static let backstop: TimeInterval = 2
    private let gate = DispatchSemaphore(value: 0)
    private let leave: @Sendable () -> Void
    private let exit: @Sendable () -> Void
    private let finished = Atomic<Bool>(false)

    /// `exit` ends the app; it runs once. `startThread` starts a thread running its block (a
    /// stand-in in tests); it is used here, at launch, only.
    public init(leave: @escaping @Sendable () -> Void, exit: @escaping @Sendable () -> Void, after: TimeInterval = backstop,
                startThread: (@escaping @Sendable () -> Void) -> Void = { block in
                    let t = Thread(block: block)
                    t.qualityOfService = .userInteractive
                    t.start()
                }) {
        self.leave = leave
        self.exit = exit
        let gate = gate
        let micros = useconds_t(max(0, after) * 1_000_000)
        startThread { [self] in
            gate.wait()
            usleep(micros)
            finish()
        }
    }

    /// The end: wake the backstop, leave the note, finish.
    public func end() {
        gate.signal()
        leave()
        finish()
    }

    private func finish() {
        guard !finished.exchange(true, ordering: .sequentiallyConsistent) else { return }
        exit()
    }
}

/// How a run of the Testing edition ends, made at launch, and how the last one did. The app calls `stalled` from the
/// stall watchdog and `quitting` first thing on every way its owner quits.
public final class RunEnding: @unchecked Sendable {
    /// How the last run ended, when its owner did not quit it.
    public let lastRun: LastRun?
    private let mark: StallNote.Running.Mark?
    private var ending: StallExit!

    /// At launch, before the watchdog starts. The rest are stand-ins in tests: `end` ends the app, `clock` gives
    /// seconds since 1970, `leave` writes the stall note.
    public init(folder: URL = StallNote.folder(), pid: Int32 = getpid(), now: Date = Date(),
                end: @escaping @Sendable () -> Void = { _exit(0) },
                clock: @escaping @Sendable () -> Int = { time(nil) },
                leave: (@Sendable (StallNote.Pen?, Int) -> Void)? = nil,
                after: TimeInterval = StallExit.backstop,
                startThread: ((@escaping @Sendable () -> Void) -> Void)? = nil) {
        // Read before anything is written again; then this run's notes (StallNote.atLaunch).
        let notes = StallNote.atLaunch(pid: pid, in: folder, now: now)
        lastRun = notes.last
        mark = notes.mark
        let pen = notes.pen
        let jot = leave ?? { pen, t in pen?.leave(at: t) }
        let leaveNote: @Sendable () -> Void = { jot(pen, clock()) }
        if let startThread {
            ending = StallExit(leave: leaveNote, exit: end, after: after, startThread: startThread)
        } else {
            ending = StallExit(leave: leaveNote, exit: end, after: after)
        }
    }

    /// The stall watchdog's end: the stall note left, then the app ended. Watchdog thread; makes nothing and takes no
    /// lock.
    public func stalled() { ending.end() }

    /// The owner is quitting: the running note is emptied, so the next launch says nothing about this run. Any thread.
    public func quitting() { mark?.clear() }

    /// Tests only: as if this run's process ended (its running note closed, which lets the note's lock go).
    func processEnded() { mark?.close() }
}
