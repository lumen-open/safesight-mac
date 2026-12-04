// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import SafeSightMacCore

private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardized

/// Every identifier keeps the exact value it had before it moved into Identifiers.swift.
@Test func identifiersKeepTheirValues() {
    #expect(Identifiers.stem == "safesightmac")
    #expect(Identifiers.Switch.lab == "SAFESIGHTMAC_LAB")
    #expect(Identifiers.Switch.testing == "SAFESIGHTMAC_TESTING")
    #if SAFESIGHTMAC_LAB
    #expect(Identifiers.Switch.models == "SAFESIGHTMAC_MODELS")
    #endif
    #expect(Identifiers.Switch.coverForm == "SAFESIGHTMAC_COVER_FORM")
    #if !SAFESIGHTMAC_TESTING
    #expect(Identifiers.Keeper.launchFile == "safesightmac.keeper.plist")
    #expect(Identifiers.Keeper.labLaunchFile == "safesightmac.lab.keeper.plist")
    #endif
    #expect(Identifiers.Queue.judge == "safesightmac.judge")
    #expect(Identifiers.Queue.capturePrefix == "safesightmac.capture.")
    #if SAFESIGHTMAC_LAB
    #expect(Identifiers.Queue.labLog == "safesightmac.lab.log")
    #endif
    #expect(Identifiers.Setting.detectorRule == "detectorRule")
    #expect(Identifiers.Setting.askedForScreenRecording == "askedForScreenRecording")
    #expect(Identifiers.File.modelsFolder == "models")
    #expect(Identifiers.File.compiledModelList == "compiled.sha256")
    #expect(Identifiers.File.noticesFolder == "notices")
    #if SAFESIGHTMAC_LAB
    #expect(Identifiers.File.labEventLog == "lab-events.log")
    #expect(Identifiers.File.labLocalModels == "models/local")
    #endif
}

/// Own identifiers are built on the stem.
@Test func identifiersShareTheStem() {
    let stem = Identifiers.stem
    var own = [Identifiers.Queue.judge, Identifiers.Queue.capturePrefix]
    #if SAFESIGHTMAC_LAB
    own += [Identifiers.Queue.labLog]
    #endif
    #if !SAFESIGHTMAC_TESTING
    own += [Identifiers.Keeper.launchFile, Identifiers.Keeper.labLaunchFile]
    #endif
    for id in own { #expect(id.hasPrefix(stem + "."), "\(id)") }
    for s in [Identifiers.Switch.lab, Identifiers.Switch.testing, Identifiers.Switch.coverForm] {
        #expect(s.hasPrefix(stem.uppercased() + "_"), "\(s)")
    }
}

/// Package.swift cannot import this module, so it names the build switches itself: they must be the same ones.
@Test func packageReadsTheSameSwitches() throws {
    let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
    #expect(manifest.contains("env[\"\(Identifiers.Switch.lab)\"]"))
    #expect(manifest.contains("env[\"\(Identifiers.Switch.testing)\"]"))
}

/// No Swift source outside the identifiers files writes these identifiers out again. The values are spelled out here,
/// so the check holds in every flavour, whichever of them that flavour compiles.
@Test func identifiersAreWrittenOnce() throws {
    var values = ["SAFESIGHTMAC_MODELS", "SAFESIGHTMAC_COVER_FORM", "safesightmac.judge", "safesightmac.lab.log",
                  "safesightmac.testing.watchdog", "detectorRule", "askedForScreenRecording", "lab-events.log",
                  "compiled.sha256", "models/compiled.sha256", "models/local", "ended-itself.txt",
                  "safesightmac.keeper.plist", "safesightmac.lab.keeper.plist"].map { "\"\($0)\"" }
    values += ["\"safesightmac.capture.", "\".safesightmac.keeper.plist\"", "\".safesightmac.lab.keeper.plist\""]
    let sources = root.appendingPathComponent("Sources")
    let files = (FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?.allObjects ?? [])
        .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && !["Identifiers.swift", "TestingIdentifiers.swift"].contains($0.lastPathComponent) }
    #expect(!files.isEmpty)
    for f in files {
        let text = try String(contentsOf: f, encoding: .utf8)
        for v in values { #expect(!text.contains(v), "\(f.lastPathComponent) writes \(v)") }
    }
}
