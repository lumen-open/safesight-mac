// SPDX-License-Identifier: Apache-2.0
// The one file the Testing edition writes itself: when its stall watchdog ends it, the time, in its own folder, so the
// next launch can say that the last run ended itself and its covers came down. Nothing from the screen. Read once at the
// next launch and removed; "Remove SafeSight Mac Testing" clears the folder (Removal). tools/testing_edition_scan.py
// allows writing, making the folder and removing only in this file.
//
// The end must be certain: the file is opened at launch, and at the end only the seconds since 1970 are written into it
// with one `pwrite`, nothing from Foundation, no allocation and no lock (`Pen.leave`). `StallExit` also arms a
// backstop that ends the app on its own thread even if that write never returns.
import Darwin
import Foundation
import SafeSightMacCore

public enum StallNote {
    public static let fileName = "ended-itself.txt"

    /// The app's own folder: Application Support/<product name> (inside the container when sandboxed).
    public static func folder() -> URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent(AppText.productName, isDirectory: true)
    }

    /// At launch: the time the last run ended itself, if it did; the file is removed. An empty file (a run that ended
    /// some other way) says nothing.
    public static func take(in folder: URL = folder()) -> Date? {
        let url = folder.appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        try? FileManager.default.removeItem(at: url)
        let text = String(decoding: data.prefix(32), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = Int(text), seconds > 0 else { return nil }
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

/// How the watchdog ends the app: a backstop is armed first, on a thread of its own, to end the app after `backstop`
/// seconds whatever happens; then the note is left and the app ends. If leaving the note hangs (a stalled disk), the
/// backstop still ends it.
public enum StallExit {
    public static let backstop: TimeInterval = 0.5

    public static func end(leave: @Sendable () -> Void, exit: @escaping @Sendable () -> Void, after: TimeInterval = backstop) {
        let t = Thread {
            Thread.sleep(forTimeInterval: after)
            exit()
        }
        t.qualityOfService = .userInteractive
        t.start()
        leave()
        exit()
    }
}
