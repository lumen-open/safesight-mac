// SPDX-License-Identifier: Apache-2.0
// LAB ONLY: the lab log's lines for large changes (LabFlashLog). Synthetic frames only.
#if SAFESIGHTMAC_LAB
import CoreGraphics
import Foundation
import Testing
@testable import Preprocess
@testable import SafeSightMacWatcher

@Suite struct LabFlashLogTests {
    // 1024 by 768 pixels at scale 1: points equal pixels.
    let d = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))

    func image(_ value: UInt8, patch: PixelRect? = nil, patchValue: UInt8 = 0) -> RGBAImage {
        var px = [UInt8](repeating: value, count: 1024 * 768 * 4)
        if let r = patch {
            for y in r.y..<r.maxY { for x in r.x..<r.maxX { for c in 0..<4 { px[(y * 1024 + x) * 4 + c] = patchValue } } }
        }
        return RGBAImage(width: 1024, height: 768, pixels: px)
    }

    // A change of exactly 480,256 pixels, as in run 22.
    let big = PixelRect(x: 0, y: 32, w: 1024, h: 469)
    let windows = [LabFlashLog.Window(pid: 77, layer: 25, number: 3, bounds: CGRect(x: 0, y: 0, width: 1024, height: 24)),
                   LabFlashLog.Window(pid: 99, layer: 0, number: 9, bounds: CGRect(x: 60, y: 30, width: 720, height: 700)),
                   LabFlashLog.Window(pid: 55, layer: 0, number: 4, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))]

    @Test func aChangeUnderTheSizeWritesNothing() {
        let log = LabFlashLog(ownPID: 1)
        let small = PixelRect(x: 0, y: 0, w: 300, h: 300)                   // 90,000 px
        let f = Fixtures.frame(image(0), display: d, scale: 1, dirty: [small], t: 1)
        #expect(log.lines(for: f, now: 1, windows: { windows }).isEmpty)
        #expect(big.area == 480_256)
    }

    /// A window that flashes between two captures and comes back the same: the frame is the last judged one, so no
    /// block differs, while the capture still reports the change.
    @Test func aFlashThatCameBackSaysNoBlockDiffers() {
        let log = LabFlashLog(ownPID: 1)
        let x = image(10)
        let f0 = Fixtures.frame(x, display: d, scale: 1, t: 0)
        log.judged(1, image: x, map: f0.map!, generation: 0)
        log.canvasChanged(at: 0.95)
        let f = Fixtures.frame(x, display: d, scale: 1, dirty: [big], t: 1)
        var asked = 0
        let lines = log.lines(for: f, now: 1, windows: { asked += 1; return windows })
        #expect(lines.count == 1 && asked == 1)
        let line = lines.first ?? ""
        #expect(line.contains("px=480256 rect=0,32,1024,469"), "\(line)")
        #expect(line.contains("pid=99 layer=0 num=9 bounds=60,30,720,700"), "the front-most window over it: \(line)")
        #expect(line.contains("differ=0 in=0"), "\(line)")
        #expect(line.contains("sinceDraw=50"), "\(line)")
        #expect(!line.contains("pid=77"), "the menu bar does not touch it")
    }

    /// The frame really changed: the differing blocks are counted, in all and inside the rectangle.
    @Test func aRealChangeCountsTheDifferingBlocks() {
        let log = LabFlashLog(ownPID: 1)
        let x = image(10)
        let f0 = Fixtures.frame(x, display: d, scale: 1, t: 0)
        log.judged(1, image: x, map: f0.map!, generation: 0)
        let y = image(10, patch: PixelRect(x: 64, y: 32, w: 64, h: 32), patchValue: 200)    // two blocks
        let f = Fixtures.frame(y, display: d, scale: 1, dirty: [big], t: 1)
        let line = log.lines(for: f, now: 1, windows: { windows }).first ?? ""
        #expect(line.contains("differ=2 in=2"), "\(line)")
        #expect(line.contains("sinceDraw=-"), "nothing drawn yet: \(line)")
    }

    /// No judged frame to compare with (or one of another stream): it says so.
    @Test func withNothingToCompareItSaysSo() {
        let log = LabFlashLog(ownPID: 1)
        let f = Fixtures.frame(image(0), display: d, scale: 1, dirty: [big], t: 1, generation: 3)
        #expect(log.lines(for: f, now: 1, windows: { windows }).first?.contains("differ=?") == true)
        log.judged(1, image: image(0), map: f.map!, generation: 2)
        #expect(log.lines(for: f, now: 1.1, windows: { windows }).first?.contains("differ=?") == true)
    }

    /// The app's own windows are never named as the one in front.
    @Test func theAppsOwnWindowsAreSkipped() {
        let own = LabFlashLog.Window(pid: 1, layer: 1990, number: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))
        let w = LabFlashLog.frontmost(over: CGRect(x: 100, y: 100, width: 10, height: 10), in: [own] + windows, excluding: 1)
        #expect(w?.pid == 99)
        #expect(LabFlashLog.frontmost(over: CGRect(x: 2000, y: 0, width: 1, height: 1), in: windows, excluding: 1) == nil)
    }

    /// At most 5 lines a second, whatever comes; the window list is not read for a frame that writes nothing.
    @Test func linesAreLimitedToFiveASecond() {
        let log = LabFlashLog(ownPID: 1)
        let two = [PixelRect(x: 0, y: 0, w: 512, h: 400), PixelRect(x: 512, y: 0, w: 512, h: 400)]
        var n = 0, reads = 0
        for k in 0..<10 {
            let f = Fixtures.frame(image(0), display: d, scale: 1, dirty: two, t: 1 + Double(k) * 0.05)
            n += log.lines(for: f, now: 1 + Double(k) * 0.05, windows: { reads += 1; return windows }).count
        }
        #expect(n == 5 && reads == 3, "\(n) lines, \(reads) reads")
        let f = Fixtures.frame(image(0), display: d, scale: 1, dirty: two, t: 2.1)
        #expect(log.lines(for: f, now: 2.1, windows: { windows }).count == 2, "a new second")
    }

    @Test func blocksAreCountedInBlockSizedCells() {
        #expect(LabFlashLog.blocks([PixelRect(x: 0, y: 0, w: 64, h: 32)]) == 2)
        #expect(LabFlashLog.blocks([PixelRect(x: 0, y: 0, w: 70, h: 32)]) == 3)
        #expect(LabFlashLog.blocks([PixelRect(x: 0, y: 0, w: 64, h: 64)], within: PixelRect(x: 0, y: 0, w: 32, h: 32)) == 1)
    }
}
#endif
