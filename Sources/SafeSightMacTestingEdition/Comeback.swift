// SPDX-License-Identifier: Apache-2.0
// How the Testing edition starts again by itself after its stall watchdog ends it, so a stuck main thread does not leave
// the screen uncovered for good (docs/TESTING-EDITION.md).
//
// It starts again in place: the same process runs its own executable afresh (`execv`), from the watchdog's thread,
// while the main thread is stuck. No other program is run and no other process is made, so nothing else needs to be
// allowed: the same process keeps its sandbox, its container and its Screen Recording permission, and the one-copy check
// never sees two copies. macOS takes the old covers down with the old program; the new one draws every display covered
// whole as soon as it starts, as at any launch.
//
// Everything is made at launch: the executable's path and the argument list, with room for the time written in at the
// end. The end itself makes nothing and takes no lock (the stuck main thread could hold one): it reads the clock,
// writes digits into memory made at launch, and calls `execv`.
//
// It never loops for ever: it starts again at most `limit` times in `window` seconds. The times of the earlier starts
// travel in the arguments, so nothing has to be written to disk at the end; past the limit the app stays ended, and the
// next launch says why (StallNote). Quit, ⌃⌥⌘Q and Remove stand it down first (`standDown`): a run its owner ended
// never starts again. tools/testing_edition_scan.py allows `execv` in this file only, and nothing else of its kind.
import Darwin
import Foundation
import Synchronization

/// The rule, apart from the process: how often it may start again, and the arguments that carry the earlier times.
public enum ComebackRule {
    /// Starts again at most this many times in `window` seconds; after that the app stays ended.
    public static let limit = 3
    /// Seconds.
    public static let window = 600
    /// The argument that marks a run started again by the watchdog, followed by the times (seconds since 1970) of every
    /// start again in the window, the latest first.
    public static let flag = TestingIdentifiers.startedAgainFlag

    /// The times that still count at `now`: those less than `window` seconds old. A time ahead of `now` (the clock was
    /// set back) still counts, so a clock change never allows more starts.
    public static func recent(_ times: [Int], now: Int) -> [Int] { times.filter { $0 > now - window } }

    /// Whether it may start again at `now`, given the earlier starts.
    public static func allowed(earlier: [Int], now: Int) -> Bool { recent(earlier, now: now).count < limit }

    /// The times this run was started again with (the latest first), or empty for a launch by its owner. Only
    /// plausible times count (after 2020, at most a day ahead of `now`); at most `limit` of them.
    public static func times(in arguments: [String], now: Int = time(nil)) -> [Int] {
        guard let i = arguments.firstIndex(of: flag) else { return [] }
        var out: [Int] = []
        for a in arguments[(i + 1)...] {
            guard let t = Int(a), t > 1_600_000_000, t <= now + 86_400 else { break }
            out.append(t)
            if out.count == limit { break }
        }
        return out
    }
}

/// The start again, made at launch. `fire` is called from the watchdog's thread at the end.
public final class Comeback: @unchecked Sendable {
    /// Room for one time: the digits and the terminating zero.
    private static let slot = 24
    private let path: UnsafeMutablePointer<CChar>
    private let flag: UnsafeMutablePointer<CChar>
    /// The argument list: the path, the flag, then up to `limit` times, then nil.
    private let argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    /// `limit + 1` buffers: the first takes the time of this end, the rest hold the earlier times written at launch.
    private let slots: UnsafeMutablePointer<CChar>
    /// The earlier times, the latest first (at most `limit` of them), and how many there are.
    private let earlier: UnsafeMutablePointer<Int>
    private let earlierCount: Int
    private let quitFlag = Atomic<Bool>(false)
    private let start: @Sendable (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Void

    /// Runs the executable at `path` in place of this program, in the same process (`execv`). Returns only if it could
    /// not. The one place the Testing edition names `execv`; it is only ever handed this app's own executable.
    public static let inPlace: @Sendable (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Void = { path, argv in
        _ = execv(path, argv)
    }

    /// `executable`: this app's own executable (`Bundle.main.executablePath`). `earlier`: the times this run was
    /// started again with (`ComebackRule.times`), the latest first. `start` runs the executable in place of this one
    /// (`execv`; a stand-in in tests) and returns only if it could not.
    public init(executable: String, earlier: [Int],
                start: @escaping @Sendable (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Void
                    = Comeback.inPlace) {
        path = strdup(executable)
        flag = strdup(ComebackRule.flag)
        argv = .allocate(capacity: ComebackRule.limit + 4)
        argv.initialize(repeating: nil, count: ComebackRule.limit + 4)
        slots = .allocate(capacity: Self.slot * (ComebackRule.limit + 1))
        slots.initialize(repeating: 0, count: Self.slot * (ComebackRule.limit + 1))
        let kept = Array(earlier.prefix(ComebackRule.limit))
        self.earlier = .allocate(capacity: max(1, kept.count))
        for (i, t) in kept.enumerated() {
            self.earlier[i] = t
            Self.digits(t, into: slots + Self.slot * (i + 1))
        }
        earlierCount = kept.count
        self.start = start
    }

    /// Quit, ⌃⌥⌘Q, Remove: from now on the end never starts the app again. Any thread.
    public func standDown() { quitFlag.store(true, ordering: .sequentiallyConsistent) }
    public var stoodDown: Bool { quitFlag.load(ordering: .sequentiallyConsistent) }

    /// The end: starts the app again in place, unless it was stood down or has already started again `limit` times in
    /// the window. Returns false when it did not (then the caller ends the app); on success it never returns. Makes
    /// nothing and takes no lock.
    @discardableResult
    public func fire(now: Int = time(nil)) -> Bool {
        guard !stoodDown else { return false }
        var n = 0
        argv[n] = path; n += 1
        argv[n] = flag; n += 1
        Self.digits(now, into: slots)
        argv[n] = slots; n += 1
        var recent = 0
        for i in 0..<earlierCount where earlier[i] > now - ComebackRule.window {
            recent += 1
            guard recent < ComebackRule.limit else { break }
            argv[n] = slots + Self.slot * (i + 1); n += 1
        }
        argv[n] = nil
        guard recent < ComebackRule.limit else { return false }
        start(path, argv)
        return false
    }

    /// Writes `value` in decimal, with a terminating zero, into `buffer` (`slot` bytes). No allocation.
    private static func digits(_ value: Int, into buffer: UnsafeMutablePointer<CChar>) {
        var n = max(value, 0), len = 0
        repeat { len += 1; n /= 10 } while n > 0
        len = min(len, slot - 1)
        n = max(value, 0)
        buffer[len] = 0
        var i = len
        repeat { i -= 1; buffer[i] = CChar(48 + n % 10); n /= 10 } while i > 0
    }
}

/// How a run of the Testing edition ends, made at launch, and how the last one did. The app calls `stalled` from the
/// stall watchdog and `quitting` first thing on every way its owner quits.
public final class RunEnding: @unchecked Sendable {
    /// How the last run ended, when its owner did not quit it.
    public let lastRun: LastRun?
    /// The times this run was started again with after a stall (the latest first); empty for a launch by its owner.
    public let startedAgain: [Int]
    private let comeback: Comeback?
    private let mark: StallNote.Running.Mark?
    private var ending: StallExit!

    /// At launch, before the watchdog starts. `arguments`: this run's (`CommandLine.arguments`). `executable`: its own
    /// (`Bundle.main.executablePath`). The rest are stand-ins in tests: `start` runs the executable in place of this
    /// one, `end` ends the app, `clock` gives seconds since 1970, `leave` writes the stall note.
    public init(arguments: [String], executable: String?, folder: URL = StallNote.folder(), pid: Int32 = getpid(),
                now: Date = Date(),
                start: @escaping @Sendable (UnsafeMutablePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Void
                    = Comeback.inPlace,
                end: @escaping @Sendable () -> Void = { _exit(0) },
                clock: @escaping @Sendable () -> Int = { time(nil) },
                leave: (@Sendable (StallNote.Pen?, Int) -> Void)? = nil,
                after: TimeInterval = StallExit.backstop,
                startThread: ((@escaping @Sendable () -> Void) -> Void)? = nil) {
        let startedAgain = ComebackRule.times(in: arguments, now: Int(now.timeIntervalSince1970))
        self.startedAgain = startedAgain
        // Read before anything is written again; then this run's notes (StallNote.atLaunch).
        let notes = StallNote.atLaunch(startedAgain: startedAgain, pid: pid, in: folder, now: now)
        lastRun = notes.last
        mark = notes.mark
        let pen = notes.pen
        let comeback = executable.map { Comeback(executable: $0, earlier: startedAgain, start: start) }
        self.comeback = comeback
        let jot = leave ?? { pen, t in pen?.leave(at: t) }
        let leaveNote: @Sendable () -> Void = { jot(pen, clock()) }
        let finish: @Sendable () -> Void = {
            comeback?.fire(now: clock())
            end()
        }
        if let startThread {
            ending = StallExit(leave: leaveNote, exit: finish, after: after, startThread: startThread)
        } else {
            ending = StallExit(leave: leaveNote, exit: finish, after: after)
        }
    }

    /// The stall watchdog's end: the stall note left, then the app started again in place, or (past the limit, once
    /// stood down, or if it cannot) ended. Watchdog thread; makes nothing and takes no lock.
    public func stalled() { ending.end() }

    /// The owner is quitting: from now on a stall ends the app without starting it again, and the running note is
    /// emptied, so the next launch says nothing about this run. Any thread.
    public func quitting() {
        comeback?.standDown()
        mark?.clear()
    }
}
