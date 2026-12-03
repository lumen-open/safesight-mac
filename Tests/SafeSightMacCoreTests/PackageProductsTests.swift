// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing

/// The cover layer can be taken on its own: the watcher, capture and cover targets are library products, beside the
/// detector (docs/HANDOVER.md, section 8).
@Test func theCoverLayerIsExportedAsLibraries() throws {
    let manifest = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../Package.swift").standardized, encoding: .utf8)
    for name in ["SafeSightMacCore", "DetectorCore", "SafeSightMacWatcher", "SafeSightMacCapture", "SafeSightMacCover"] {
        #expect(manifest.contains(".library(name: \"\(name)\", targets: [\"\(name)\"])"), "\(name)")
    }
}
