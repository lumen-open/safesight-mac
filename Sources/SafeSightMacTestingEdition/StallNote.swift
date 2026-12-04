// SPDX-License-Identifier: Apache-2.0
// The one file the Testing edition writes itself: when its stall watchdog ends it, the time, in its own folder, so the
// next launch can say that the last run ended itself and its covers came down. Nothing from the screen. Read once at the
// next launch and removed; "Remove SafeSight Mac Testing" clears the folder (Removal). tools/testing_edition_scan.py
// allows writing, making the folder and removing only in this file.
//
// The end must be certain: the file is opened at launch, and at the end only the seconds since 1970 are written into it
// with one `pwrite`, nothing from Foundation, no allocation and no lock (`Pen.leave`). `StallExit` starts a backstop
// thread at launch that, once woken at the end, ends the app on its own even if that write never returns.
import Darwin
import Foundation
import SafeSightMacCore

public enum StallNote {
    public static let fileName = TestingIdentifiers.stallNoteFile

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
        guard let seconds = Int(text), seconds > 1_600_000_000, TimeInterval(seconds) <= now.timeIntervalSince1970 + 86_400
        else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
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
}

/// How the watchdog ends the app. Made at launch: the backstop's thread is started then and waits. At the end, `end`
/// only wakes it (a semaphore signal: nothing is made, nothing allocated), leaves the note with one `pwrite`, and ends
/// the app. If leaving the note hangs (a stalled disk), the backstop ends the app `after` seconds later. Nothing on the
/// end path waits for a lock the stuck main thread could hold.
public final class StallExit: @unchecked Sendable {
    public static let backstop: TimeInterval = 0.5
    private let gate = DispatchSemaphore(value: 0)
    private let leave: @Sendable () -> Void
    private let exit: @Sendable () -> Void

    /// `startThread` starts a thread running its block (a stand-in in tests); it is used here, at launch, only.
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
        startThread {
            gate.wait()
            usleep(micros)
            exit()
        }
    }

    /// The end: wake the backstop, leave the note, end the app.
    public func end() {
        gate.signal()
        leave()
        exit()
    }
}
