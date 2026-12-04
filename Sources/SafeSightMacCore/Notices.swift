// SPDX-License-Identifier: Apache-2.0
// The licence notices the app shows under "Acknowledgements": the project's NOTICE and LICENSE, and every upstream
// licence in LICENSES/ (the models' among them). tools/make-app.sh copies them into the app's Resources/notices folder
// as they are in the repository; the app reads them from there and from nowhere else. Nothing is fetched.
import Foundation

public struct Notice: Equatable, Sendable {
    /// The file's path inside the notices folder, such as "NOTICE" or "LICENSES/upstream-nsfwjs-MIT.txt".
    public let path: String
    /// The file's text, exactly as it is; nil when the file could not be read as text. The page then still names
    /// the file and says so (AppText.noticeUnreadable), so no notice drops out of the list unseen.
    public let text: String?
}

public enum Notices {
    /// The project's own files, in this order, before the upstream licences.
    public static let projectFiles = ["NOTICE", "LICENSE"]
    /// The folder of upstream licences.
    public static let upstreamFolder = "LICENSES"

    /// The notices folder inside the running app.
    public static var bundled: URL? {
        Bundle.main.resourceURL?.appendingPathComponent(Identifiers.File.noticesFolder, isDirectory: true)
    }

    /// The relative paths of every notice in `folder`: NOTICE, LICENSE, then each file in LICENSES/ by name. A file
    /// that is missing is left out.
    public static func paths(in folder: URL) -> [String] {
        let fm = FileManager.default
        let own = projectFiles.filter { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        let upstream = ((try? fm.contentsOfDirectory(atPath: folder.appendingPathComponent(upstreamFolder).path)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
            .map { upstreamFolder + "/" + $0 }
        return own + upstream
    }

    /// Every notice in `folder`, read as it is, by its path on disk. Empty when there is no folder. A file that cannot be
    /// read as UTF-8 text stays in the list, with no text.
    public static func read(from folder: URL?) -> [Notice] {
        guard let folder else { return [] }
        return paths(in: folder).map { p in
            Notice(path: p, text: FileManager.default.contents(atPath: folder.appendingPathComponent(p).path)
                .flatMap { String(data: $0, encoding: .utf8) })
        }
    }
}
