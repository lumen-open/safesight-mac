// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import SafeSightMacCore

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized

/// Acknowledgements lists every notice file the repository holds: NOTICE, LICENSE and each file in LICENSES/.
@Test func theNoticesAreEveryNoticeFileInTheRepository() throws {
    let upstream = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("LICENSES").path)
        .filter { !$0.hasPrefix(".") }.sorted().map { "LICENSES/" + $0 }
    #expect(!upstream.isEmpty)
    #expect(Notices.paths(in: root) == ["NOTICE", "LICENSE"] + upstream)
}

/// Each notice is the file's own text, unchanged.
@Test func eachNoticeIsTheFilesTextAsItIs() throws {
    let notices = Notices.read(from: root)
    #expect(notices.map(\.path) == Notices.paths(in: root))
    for n in notices {
        #expect(n.text == (try String(contentsOf: root.appendingPathComponent(n.path), encoding: .utf8)), "\(n.path)")
        #expect(n.text?.isEmpty == false, "\(n.path)")
    }
    #expect(notices.first?.text?.contains("Apache License") == true)
}

/// A file that is not UTF-8 text stays in the list, by name, with no text: nothing drops out unseen.
@Test func anUnreadableNoticeStaysInTheList() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("safesightmac-notices-\(UUID().uuidString)")
    try fm.createDirectory(at: dir.appendingPathComponent("LICENSES"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    #expect(fm.createFile(atPath: dir.appendingPathComponent("NOTICE").path, contents: Data("Plain text\n".utf8)))
    #expect(fm.createFile(atPath: dir.appendingPathComponent("LICENSES/bad.txt").path, contents: Data([0xFF, 0xFE, 0xC3, 0x28])))
    let notices = Notices.read(from: dir)
    #expect(notices == [Notice(path: "NOTICE", text: "Plain text\n"), Notice(path: "LICENSES/bad.txt", text: nil)])
}

/// No folder, or an empty one, gives no notices (the window then says where they are).
@Test func noFolderMeansNoNotices() throws {
    #expect(Notices.read(from: nil).isEmpty)
    let empty = FileManager.default.temporaryDirectory.appendingPathComponent("safesightmac-notices-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: empty) }
    #expect(Notices.read(from: empty).isEmpty)
}

/// The app is assembled with the same files, in the folder the app reads.
@Test func makeAppCopiesEveryNoticeIntoTheApp() throws {
    let script = try String(contentsOf: root.appendingPathComponent("tools/make-app.sh"), encoding: .utf8)
    let folder = "$app/Contents/Resources/\(Identifiers.File.noticesFolder)"
    #expect(script.contains("cp NOTICE LICENSE \"\(folder)/\""))
    #expect(script.contains("cp LICENSES/* \"\(folder)/LICENSES/\""))
}
