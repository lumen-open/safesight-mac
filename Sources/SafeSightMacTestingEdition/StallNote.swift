// SPDX-License-Identifier: Apache-2.0
// The one file the Testing edition writes itself: when its stall watchdog ends it, the time, in its own folder, so the
// next launch can say that the last run ended itself and its covers came down. Nothing from the screen. Read once at the
// next launch and removed; "Remove SafeSight Mac Testing" clears the folder (Removal). tools/testing_edition_scan.py
// allows writing, making the folder and removing only in this file.
import Foundation
import SafeSightMacCore

/// The one line the Testing edition leaves when its watchdog ended it, so the next launch can say its covers came down:
/// the time only, in a small file inside its own folder (the sandbox container). Nothing from the screen.
public enum StallNote {
    public static let fileName = "ended-itself.txt"

    /// The app's own folder: Application Support/<product name> (inside the container when sandboxed).
    public static func folder() -> URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent(AppText.productName, isDirectory: true)
    }

    /// Leaves the note. Called just before the app ends, off the main thread.
    public static func leave(_ date: Date, in folder: URL = folder()) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let line = ISO8601DateFormatter().string(from: date) + "\n"
        try? Data(line.utf8).write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    /// The time in the note, if one was left; the note is removed. At launch.
    public static func take(in folder: URL = folder()) -> Date? {
        let url = folder.appendingPathComponent(fileName)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        try? FileManager.default.removeItem(at: url)
        let text = String(decoding: data.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ISO8601DateFormatter().date(from: text)
    }
}
