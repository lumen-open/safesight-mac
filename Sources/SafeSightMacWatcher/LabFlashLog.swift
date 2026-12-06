// SPDX-License-Identifier: Apache-2.0
// LAB ONLY (compiled only with SAFESIGHTMAC_LAB, never in a release or Testing build): for a large change the capture
// reports (`minPixels` or more), which window is in front of each changed rectangle, and whether the new frame differs
// from the last judged frame at all (a window that flashes between two captures and comes back the same). It reads the
// window list's numbers only (pid, layer, window number, bounds): never a pixel, a window title or an app's name. The
// app writes its lines to the lab event log. Nothing here changes what is judged or covered.
#if SAFESIGHTMAC_LAB
import CoreGraphics
import Foundation
import Preprocess

public final class LabFlashLog: @unchecked Sendable {
    /// Changes this large or larger (frame pixels, summed over the reported rectangles) are looked at.
    public static let minPixels = 100_000
    /// At most this many lines a second.
    public static let linesPerSecond = 5

    /// One on-screen window, as the window list gives it (front to back).
    public struct Window: Equatable, Sendable {
        public var pid: Int32, layer: Int, number: UInt32, bounds: CGRect
        public init(pid: Int32, layer: Int, number: UInt32, bounds: CGRect) {
            self.pid = pid; self.layer = layer; self.number = number; self.bounds = bounds
        }
    }

    private let lock = NSLock()
    private let ownPID: Int32
    private var judged: [UInt32: (image: RGBAImage, map: CaptureMap, generation: Int)] = [:]
    private var canvasChangedAt: TimeInterval?
    private var second: TimeInterval = -.infinity
    private var linesThisSecond = 0

    public init(ownPID: Int32) { self.ownPID = ownPID }

    /// A complete frame was judged (the judging queue).
    public func judged(_ display: UInt32, image: RGBAImage, map: CaptureMap, generation: Int) {
        lock.withLock { judged[display] = (image, map, generation) }
    }

    /// The presenter changed what is drawn (the main thread).
    public func canvasChanged(at t: TimeInterval) { lock.withLock { canvasChangedAt = t } }

    /// The lines for a captured frame (any capture queue): one for each changed rectangle of a change of `minPixels` or
    /// more, within `linesPerSecond`. `windows` is read only when a line will be written.
    public func lines(for f: CapturedFrame, now: TimeInterval, windows: () -> [Window]) -> [String] {
        guard let dirty = f.dirty, !dirty.isEmpty else { return [] }
        let px = dirty.reduce(0) { $0 + $1.area }
        guard px >= Self.minPixels else { return [] }
        let (room, last, since) = lock.withLock { () -> (Int, (image: RGBAImage, map: CaptureMap, generation: Int)?, TimeInterval?) in
            if now - second >= 1 { second = now; linesThisSecond = 0 }
            let room = min(dirty.count, Self.linesPerSecond - linesThisSecond)
            if room > 0 { linesThisSecond += room }
            return (room, judged[f.display.id], canvasChangedAt)
        }
        guard room > 0 else { return [] }
        // Where the new frame differs from the last judged one, in `DirtyRegions.block` blocks (nil: not comparable).
        var differing: [PixelRect]?
        if let img = f.image, let last, last.map == f.map, last.generation == f.generation {
            differing = DirtyRegions.changedBlocks(old: last.image, new: img)
        }
        let list = windows()
        let sinceDraw = since.map { String(format: "%.0f", (now - $0) * 1000) } ?? "-"
        return dirty.prefix(room).map { r in
            let g = f.map?.toGlobal(r)
            let w = g.flatMap { Self.frontmost(over: $0, in: list, excluding: ownPID) }
            let win = w.map { "pid=\($0.pid) layer=\($0.layer) num=\($0.number) bounds=\(Self.text($0.bounds))" } ?? "win=-"
            let diff = differing.map { d in "differ=\(Self.blocks(d)) in=\(Self.blocks(d, within: r))" } ?? "differ=?"
            return "flash d=\(f.display.id) g=\(f.generation) px=\(px) rect=\(r.x),\(r.y),\(r.w),\(r.h) pt=\(g.map(Self.text) ?? "-") "
                + "\(win) \(diff) sinceDraw=\(sinceDraw)"
        }
    }

    /// The front-most window over `rect` (global points) not owned by `pid`.
    public static func frontmost(over rect: CGRect, in windows: [Window], excluding pid: Int32) -> Window? {
        windows.first { $0.pid != pid && $0.bounds.intersects(rect) }
    }

    /// The number of `DirtyRegions.block`-sized blocks in `rects`, only those inside `within` if given.
    public static func blocks(_ rects: [PixelRect], within: PixelRect? = nil) -> Int {
        let b = DirtyRegions.block
        var n = 0
        for r in rects {
            var y = r.y
            while y < r.maxY {
                var x = r.x
                while x < r.maxX {
                    let cell = PixelRect(x: x, y: y, w: min(b, r.maxX - x), h: min(b, r.maxY - y))
                    if within.map({ $0.intersects(cell) }) ?? true { n += 1 }
                    x += b
                }
                y += b
            }
        }
        return n
    }

    static func text(_ r: CGRect) -> String {
        "\(Int(r.minX.rounded())),\(Int(r.minY.rounded())),\(Int(r.width.rounded())),\(Int(r.height.rounded()))"
    }
}
#endif
