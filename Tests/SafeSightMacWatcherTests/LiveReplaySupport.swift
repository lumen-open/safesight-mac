// SPDX-License-Identifier: Apache-2.0
// The virtual Mac's sixth live run (4 December 2026), replayed off the screen.
//
// The earlier simulations (`RuleJudge`, `ScreenSim`) ran a 1024 by 768 frame at 1x with a hand-made list of pictures, and
// turned out more hopeful than the screen each time. This replay keeps what the live run had:
// - frames at 2x (2048 by 1536 pixels), so the 32-pixel change blocks and the detector's 512-pixel slices are the size
//   they were (16 and 256 points);
// - the window list the virtual Mac's lab log and window dumps showed, with Notification Center's and the Dock's windows
//   the size of the display in front of every app (so almost everything is judged as one window's);
// - the frames the capture sent, at their logged times, with the logged changed areas, and "nothing changed" frames in
//   between, through the app's own mailbox (`FrameMailbox`) while a look is running;
// - a judge with the detector's entries, order of work, slices, thin strips, clean-cache rule and "judged earlier"
//   (`ReplayJudge`), whose costs are the logged ones: about 6 ms a judgement (the live looks' fit), the finder and the exact keys paid
//   per pixel of a call's area when not cached, and the register's judging budget.
// Time is the judge's simulated clock. Synthetic rectangles and noise only; nothing here reads a real screen.
import CoreGraphics
import Foundation
import Preprocess
@testable import DetectorCore
@testable import SafeSightMacWatcher

/// A fake detector with the real one's entries, order of work and cache rules, and the virtual Mac's costs. It never
/// reads pixels: what the screen shows is told to it as pictures (with an identity and a version each) and as a version
/// per 32-pixel block, kept in step with the frames the replay paints.
final class ReplayJudge: Judging {
    /// A picture the finder proposes, in frame pixels. `id` is what it shows (the detector's keys are pixels, not places),
    /// `version` counts changes to it; `borderline`: judged clean but never clearly clean (never remembered, `CLEAN_STICKY`).
    struct Picture { var rect: PixelRect; var id: Int; var version = 0; var borderline = false; var flagged = false }
    var pictures: [Picture]
    let width: Int, height: Int
    static let block = 32
    var cols: Int { (width + Self.block - 1) / Self.block }
    /// What each 32-pixel block shows (0: the screen as it started), for the keys of whole passes and slices.
    var blockState: [UInt64]
    /// Whole passes and slices holding a borderline picture are borderline too (as `RuleJudge`).
    var bigPassesBorderline = true
    /// Whole passes and slices over this many pixels or more are borderline whatever they hold (a whole screen of interface).
    var bigBorderlineFromPixels = Int.max
    // Costs, in milliseconds.
    var msPerJudgement = 6.0
    var msPerCall = 0.1
    var hashMsPer10kPixels = 0.19
    var finderMsPer10kPixels = 0.75
    var clockNs: UInt64 = 1_000_000_000
    /// A piece costs 2 judgements (the two family models), small or not: the app's model bundle has no small-picture models
    /// (students). The seventh run's replay charged 4 for small pieces, reading the live calls' even counts as students.
    func cost(_ r: PixelRect, pieces: Int) -> Int { pieces * 2 }
    /// As `Detector.sharesIdenticalEntries` (off, as in the app): entries over the same rectangle, in the same pieces, share
    /// one key and outcome (a whole pass over exactly a picture).
    var sharesIdenticalEntries = false

    init(width: Int, height: Int, pictures: [Picture]) {
        self.width = width; self.height = height
        self.pictures = pictures
        blockState = Array(repeating: 0, count: ((width + 31) / 32) * ((height + 31) / 32))
    }

    // MARK: What the screen shows

    /// The content under `r` changed to `state` (nil: something never seen before). Pictures there change with it.
    func change(_ r: PixelRect, state: UInt64?) {
        serialChange += 1
        let s = state ?? (UInt64(1) << 40 | serialChange)
        guard let c = r.clamped(width: width, height: height), c.w > 0, c.h > 0 else { return }
        if let pv = pageView, pv.area.intersects(c) { pageView = nil }
        for by in (c.y / Self.block)...((c.maxY - 1) / Self.block) {
            for bx in (c.x / Self.block)...((c.maxX - 1) / Self.block) { blockState[by * cols + bx] = s }
        }
        for i in pictures.indices where pictures[i].rect.intersects(c) {
            pictures[i].version = Int(truncatingIfNeeded: s)
        }
    }
    var serialChange: UInt64 = 0
    /// The blocks under `r` show `state` now; the pictures there are left as they are (a page scrolled: they moved).
    func setBlocks(_ r: PixelRect, state s: UInt64) {
        serialChange += 1
        guard let c = r.clamped(width: width, height: height), c.w > 0, c.h > 0 else { return }
        for by in (c.y / Self.block)...((c.maxY - 1) / Self.block) {
            for bx in (c.x / Self.block)...((c.maxX - 1) / Self.block) { blockState[by * cols + bx] = s }
        }
    }

    static func fnv(_ h: inout UInt64, _ v: UInt64) {
        var x = v
        for _ in 0..<8 { h ^= x & 0xFF; h = h &* 0x100000001B3; x >>= 8 }
    }
    /// A scrolled page on screen: its area and how far it is scrolled. A rectangle wholly inside it shows the page's pixels
    /// at its place on the page, wherever that is on screen, so its content is that place (the detector's keys are the
    /// pixels, not the place on screen): a slice that follows the scrolling sees what it saw before.
    var pageView: (area: PixelRect, offset: Int)?
    /// The content of a rectangle (for whole passes and slices): its place and size and what each block in it shows.
    func content(_ r: PixelRect) -> UInt64 {
        var h: UInt64 = 0xCBF29CE484222325
        if let pv = pageView, pv.area.intersection(r) == r {
            Self.fnv(&h, 0x9A6E); Self.fnv(&h, UInt64(r.x)); Self.fnv(&h, UInt64(r.y - pv.area.y + pv.offset)); Self.fnv(&h, UInt64(r.w)); Self.fnv(&h, UInt64(r.h))
            return h
        }
        Self.fnv(&h, UInt64(r.x)); Self.fnv(&h, UInt64(r.y)); Self.fnv(&h, UInt64(r.w)); Self.fnv(&h, UInt64(r.h))
        guard let c = r.clamped(width: width, height: height), c.w > 0, c.h > 0 else { return h }
        for by in (c.y / Self.block)...((c.maxY - 1) / Self.block) {
            for bx in (c.x / Self.block)...((c.maxX - 1) / Self.block) { Self.fnv(&h, blockState[by * cols + bx]) }
        }
        return h
    }

    // MARK: Entries

    struct Key: Hashable { var pass: JudgePass; var rect: PixelRect; var content: UInt64 }
    struct Task { var key: Key; var rect: PixelRect; var cost: Int; var borderline: Bool; var flag: Bool; var pass: JudgePass }

    /// A call's entries, as `Detector.judge` builds them: the pictures the finder proposes in the area (cut to it; a cut
    /// picture is another picture), smallest first; the whole pass (a thin strip grown to 64 pixels, no slices); the slices.
    func tasks(_ area: PixelRect, _ ctx: JudgeContext) -> [Task] {
        let A = area.clamped(width: width, height: height) ?? area
        var regions: [(PixelRect, Picture)] = []
        for p in pictures {
            guard let c = p.rect.intersection(A), min(c.w, c.h) >= 10 else { continue }
            regions.append((c, p))
        }
        regions.sort { ($0.0.shortSide, $0.0.y, $0.0.x) < ($1.0.shortSide, $1.0.y, $1.0.x) }
        var out: [Task] = regions.map { c, p in
            var h: UInt64 = 0xCBF29CE484222325
            Self.fnv(&h, UInt64(p.id)); Self.fnv(&h, UInt64(bitPattern: Int64(p.version)))
            Self.fnv(&h, UInt64(c.x - p.rect.x)); Self.fnv(&h, UInt64(c.y - p.rect.y)); Self.fnv(&h, UInt64(c.w)); Self.fnv(&h, UInt64(c.h))
            return Task(key: Key(pass: .region, rect: PixelRect(x: 0, y: 0, w: c.w, h: c.h), content: h), rect: c,
                        cost: cost(c, pieces: Detector.pieces(c).count), borderline: p.borderline, flag: p.flagged, pass: .region)
        }
        func big(_ r: PixelRect) -> Bool {
            r.w * r.h >= bigBorderlineFromPixels || (bigPassesBorderline && pictures.contains { $0.borderline && $0.rect.intersects(r) })
        }
        let thin = A.shortSide < Detector.thinBelow && max(A.w, A.h) > 2 * A.shortSide
        let W = thin ? Detector.grown(A, to: Detector.thinBelow, width: width, height: height) : A
        // As the detector with `sharesIdenticalEntries`: an entry over exactly an earlier entry's rectangle, in the same
        // pieces, shares its key and outcome (off, as in the app, they stay apart).
        func entry(_ r: PixelRect, _ pass: JudgePass, cost c: Int, samePieces: (PixelRect) -> Bool) -> Task {
            if sharesIdenticalEntries, let t = out.first(where: { $0.rect == r && samePieces(r) }) {
                return Task(key: t.key, rect: r, cost: t.cost, borderline: t.borderline, flag: t.flag, pass: pass)
            }
            return Task(key: Key(pass: pass, rect: r, content: content(r)), rect: r, cost: c, borderline: big(r), flag: false, pass: pass)
        }
        out.append(entry(W, .whole, cost: cost(W, pieces: Detector.pieces(W).count), samePieces: { _ in true }))
        for s in thin ? [] : Detector.slices(A, size: 512, stride: 384, anchor: ctx.sliceAnchor) {
            out.append(entry(s, .slice, cost: 2, samePieces: { Detector.pieces($0) == [$0] }))
        }
        return out
    }

    // MARK: The clean-cache rule and "judged earlier"

    var cleanRuns: [Key: Int] = [:]
    var marked: Set<Key> = []
    var flaggedKeys: Set<Key> = []
    /// Judged clear, not reusable yet: when (serial, for the order of work; and time, for `rejudgeDue`).
    var seen: [Key: (serial: Int, at: Double)] = [:]
    var serial = 0
    func reusable(_ k: Key) -> Bool { !marked.contains(k) && (cleanRuns[k] ?? 0) >= VerdictCache.CLEAN_CHECKS }
    func waiting(_ k: Key) -> Bool { !marked.contains(k) && (cleanRuns[k] ?? 0) > 0 && (cleanRuns[k] ?? 0) < VerdictCache.CLEAN_CHECKS }

    // MARK: Costs

    struct FinderKey: Hashable { var area: PixelRect; var content: UInt64 }
    var finderSeen: [FinderKey: Int] = [:]
    var finderSerial = 0
    var hashedThisFrame: Set<PixelRect> = []
    var lastOverheadMs = 0.0
    /// The pipeline's own time in the look under way (planning, comparing pixels, motion), charged to the clock before the
    /// look's first call, so the look's time limit counts it as it does live.
    var lookOverheadMs = 0.0
    /// A frame with new pixels reached the judge: the exact keys are worked out again (the detector keeps a frame's keys).
    func newFrame() { hashedThisFrame = [] }
    func callCost(_ area: PixelRect) {
        if lookOverheadMs > 0 { clockNs += UInt64(lookOverheadMs * 1_000_000); lookOverheadMs = 0 }
        let a = Double(area.w * area.h) / 10_000
        var ms = msPerCall
        if !hashedThisFrame.contains(area) { ms += a * hashMsPer10kPixels; hashedThisFrame.insert(area) }
        let fk = FinderKey(area: area, content: content(area))
        // The finder's cache (`FinderCache`, 512 entries) keeps its proposals for exactly these pixels.
        if finderSeen[fk] == nil { ms += a * finderMsPer10kPixels }
        finderSerial += 1
        finderSeen[fk] = finderSerial
        if finderSeen.count > FinderCache.defaultCapacity, let oldest = finderSeen.min(by: { $0.value < $1.value }) { finderSeen[oldest.key] = nil }
        lastOverheadMs = ms
        workMs += ms
        clockNs += UInt64(ms * 1_000_000)
    }

    // MARK: Counters, for the measurements

    var judgements = 0, calls = 0
    /// The judge's own time so far (models, the finder and the exact keys), in milliseconds: the CPU the judging takes.
    var workMs = 0.0
    var now = 0.0
    /// Judgements spent on entries already judged clean before on the same pixels (borderline ones and ones waiting for
    /// their clean checks), and on entries never judged.
    var judgementsAgain = 0, judgementsFresh = 0
    var onCall: ((PixelRect, Int, FrameVerdict) -> Void)?
    /// Calls and judgements by kind: a window's calls (step 3), covers judged on their own (3b), background second checks
    /// (3c); `starved`: calls given less than one entry's cheapest cost (2).
    struct Use { var calls = 0, judgements = 0, starved = 0 }
    var window = Use(), own = Use(), second = Use()
    var trace = false

    func run(_ all: [Task], budget: Int, only: ((Task) -> Bool)? = nil) -> FrameVerdict {
        serial += 1; calls += 1
        var left = min(budget, Register.DETECTOR_CALL_CAP), spent = 0, nextCost = 0, overloaded = 0
        var fresh: [Task] = [], again: [Task] = [], firstOf: Set<Key> = []
        // Each entry's verdict, by its place in the call: the cached ones now, the rest once judged.
        var out = [RegionVerdict?](repeating: nil, count: all.count)
        var asked: [Int] = []
        for (k, t) in all.enumerated() where only?(t) ?? true {
            if only == nil && (reusable(t.key) || flaggedKeys.contains(t.key)) {
                let flag = flaggedKeys.contains(t.key)
                out[k] = RegionVerdict(rect: t.rect, display: flag ? .cover : .clear, reason: flag ? .bothFamilies : .judgedClean, pass: t.pass)
                continue
            }
            asked.append(k)
            if firstOf.contains(t.key) { continue }
            firstOf.insert(t.key)
            if seen[t.key] == nil { fresh.append(t) } else { again.append(t) }
        }
        // As the detector: the entry carrying the whole pass's key comes second (shared, that is the picture's entry).
        let wholeKey = all.first { $0.pass == .whole }?.key
        if let w = fresh.firstIndex(where: { $0.key == wholeKey }), w > 1 { fresh.insert(fresh.remove(at: w), at: 1) }
        again.sort { seen[$0.key]!.serial < seen[$1.key]!.serial }
        var judged: [Key: Bool] = [:]
        for t in fresh + again {
            if t.cost > left { if nextCost == 0 { nextCost = t.cost }; continue }
            left -= t.cost; spent += t.cost
            if seen[t.key] != nil { judgementsAgain += t.cost } else { judgementsFresh += t.cost }
            if t.flag { flaggedKeys.insert(t.key); marked.insert(t.key); cleanRuns[t.key] = 0 }
            else if t.borderline { marked.insert(t.key); cleanRuns[t.key] = 0 }
            else { cleanRuns[t.key, default: 0] += 1 }
            if !t.flag && !reusable(t.key) { seen[t.key] = (serial, now) } else { seen[t.key] = nil }
            judged[t.key] = t.flag
        }
        for k in asked {
            let t = all[k]
            if let flag = judged[t.key] {
                out[k] = RegionVerdict(rect: t.rect, display: flag ? .cover : .clear, reason: flag ? .bothFamilies : .judgedClean, pass: t.pass)
            } else if only != nil {
                continue
            } else if let s = seen[t.key] {
                out[k] = RegionVerdict(rect: t.rect, display: .clear, reason: now - s.at >= 30 ? .rejudgeDue : .judgedEarlier, pass: t.pass)
            } else {
                overloaded += 1
                out[k] = RegionVerdict(rect: t.rect, display: t.pass == .region ? .contain : .cover, reason: .overload, pass: t.pass)
            }
        }
        // In the call's order of entries, as the detector reports them (pictures, the whole pass, the slices): the pipeline
        // makes covers in this order, and a cover for an entry left unjudged goes into one already made that holds it.
        // (Reported in the order of work, the whole pass came second, and every picture left unjudged went into its cover:
        // the replay held a handful of covers where the live run held about 470.)
        let verdicts = out.compactMap { $0 }
        clockNs += UInt64(Double(spent) * msPerJudgement * 1_000_000)
        workMs += Double(spent) * msPerJudgement
        judgements += spent
        let w = Set(all.map(\.key).filter(waiting)).count
        return FrameVerdict(regions: verdicts, coverWindow: false, strike: false, hot: false, judgements: spent, overloaded: overloaded,
                            nextCost: nextCost, secondChecksLeft: w)
    }

    /// Real time spent in this fake judge (nanoseconds), to tell the pipeline's own time from it on the machine running.
    var realNs: UInt64 = 0
    func timed<T>(_ f: () -> T) -> T {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer { realNs += DispatchTime.now().uptimeNanoseconds - t0 }
        return f()
    }

    func judgeArea(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int,
                   progress: ((JudgeProgress) -> Void)?) -> FrameVerdict {
        timed { judgeAreaTimed(frame, context: context, within: area, budget: budget) }
    }
    func judgeAreaTimed(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int) -> FrameVerdict {
        let all = tasks(area, context)
        callCost(area)
        var v = run(all, budget: budget)
        v.overheadMs = lastOverheadMs
        // A cover judged on its own (step 3b) is the only call made without the window's slice anchor.
        if context.sliceAnchor == nil { own.calls += 1; own.judgements += v.judgements; if budget < 2 { own.starved += 1 } }
        else { window.calls += 1; window.judgements += v.judgements; if budget < 2 { window.starved += 1 } }
        onCall?(area, budget, v)
        if trace { print(String(format: "    call %@ anchor %@ budget %d jd %d ovl %d next %d", "\(area)", context.sliceAnchor == nil ? "no" : "yes", budget, v.judgements, v.overloaded, v.nextCost)) }
        return v
    }

    func checkAgainInBackground(_ frame: RGBAImage, context: JudgeContext, within area: PixelRect, budget: Int) -> FrameVerdict? {
        timed { checkAgainTimed(context: context, within: area, budget: budget) }
    }
    func checkAgainTimed(context: JudgeContext, within area: PixelRect, budget: Int) -> FrameVerdict? {
        callCost(area)
        var v = run(tasks(area, context), budget: budget, only: { self.waiting($0.key) })
        v.overheadMs = lastOverheadMs
        second.calls += 1; second.judgements += v.judgements
        return v
    }

    func pictureRegions(_ frame: RGBAImage, within area: PixelRect) -> [PixelRect]? {
        timed {
            callCost(area)
            return pictures.compactMap { p in p.rect.intersection(area).flatMap { min($0.w, $0.h) >= 10 ? $0 : nil } }
        }
    }
    func setRule(_ rule: DetectorRule) {}
}

/// The virtual Mac's screen in the sixth run: its window lists, and the pictures its finder would propose (frame pixels at
/// 2x). Synthetic: rectangles where the desktop's icons, words and widgets were, not their contents.
enum VMSixScreen {
    static let display = DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))
    static let width = 2048, height = 1536

    /// Session 2's window list at launch (`launch2-winlist.txt`, the lab log's launch line): the recording indicator, the
    /// menu bar, Notification Center's and the Dock's windows the size of the display, Safari behind Finder.
    static var sessionTwoWindows: [WindowInfo] {
        [WindowInfo(number: 1, ownerPID: 174, layer: WindowInfo.cursorLevel, bounds: CGRect(x: 7, y: 670, width: 28, height: 40), systemOverlay: true),
         WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 3, ownerPID: 472, layer: 21, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 4, ownerPID: 423, layer: 20, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 5, ownerPID: 18206, layer: 0, bounds: CGRect(x: 0, y: 30, width: 1024, height: 678)),
         WindowInfo(number: 6, ownerPID: 427, layer: 0, bounds: CGRect(x: 52, y: 91, width: 920, height: 436))]
    }

    /// Session 1's window list (`winlist-start.txt`): the menu bar's items, the menu bar, Notification Center's and the
    /// Dock's windows the size of the display, the Finder window; the desktop's own windows behind.
    static var sessionOneWindows: [WindowInfo] {
        [WindowInfo(number: 11, ownerPID: 424, layer: 25, bounds: CGRect(x: 812, y: 0, width: 32, height: 30)),
         WindowInfo(number: 12, ownerPID: 424, layer: 25, bounds: CGRect(x: 844, y: 0, width: 42, height: 30)),
         WindowInfo(number: 13, ownerPID: 424, layer: 25, bounds: CGRect(x: 886, y: 0, width: 138, height: 30)),
         WindowInfo(number: 2, ownerPID: 174, layer: 24, bounds: CGRect(x: 0, y: 0, width: 1024, height: 30)),
         WindowInfo(number: 3, ownerPID: 472, layer: 21, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 4, ownerPID: 423, layer: 20, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 6, ownerPID: 427, layer: 0, bounds: CGRect(x: 52, y: 91, width: 920, height: 436)),
         WindowInfo(number: 20, ownerPID: 472, layer: -2147483601, bounds: CGRect(x: 8, y: 218, width: 360, height: 180)),
         WindowInfo(number: 21, ownerPID: 472, layer: -2147483601, bounds: CGRect(x: 188, y: 38, width: 180, height: 180)),
         WindowInfo(number: 22, ownerPID: 472, layer: -2147483601, bounds: CGRect(x: 8, y: 38, width: 180, height: 180)),
         WindowInfo(number: 23, ownerPID: 427, layer: -2147483603, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768)),
         WindowInfo(number: 24, ownerPID: 423, layer: -2147483624, bounds: CGRect(x: 0, y: 0, width: 1024, height: 768))]
    }

    /// The pictures, in points (converted to pixels below). `borderlineEvery`: every so many is borderline.
    static func pictures(safari: Bool, borderlineEvery: Int = 3, textRows: Int = 8) -> [ReplayJudge.Picture] {
        var pts: [CGRect] = []
        // The menu bar: the Apple menu, the menus' names, the status items, the clock.
        pts.append(CGRect(x: 16, y: 7, width: 16, height: 16))
        var x: CGFloat = 46
        for w in [44.0, 28, 30, 36, 24, 56, 34] { pts.append(CGRect(x: x, y: 8, width: w, height: 14)); x += w + 14 }
        for k in 0..<5 { pts.append(CGRect(x: 820 + 30 * CGFloat(k), y: 7, width: 18, height: 16)) }
        pts.append(CGRect(x: 960, y: 8, width: 48, height: 14))
        // The Dock: icons, and the finder's boxes around icon pairs.
        for k in 0..<19 { pts.append(CGRect(x: 40 + 50 * CGFloat(k), y: 710, width: 46, height: 46)) }
        for k in stride(from: 0, to: 18, by: 2) { pts.append(CGRect(x: 40 + 50 * CGFloat(k), y: 708, width: 96, height: 54)) }
        // Desktop widgets, where they show (left of and above the Finder window).
        pts += [CGRect(x: 16, y: 46, width: 60, height: 18), CGRect(x: 16, y: 70, width: 150, height: 20), CGRect(x: 196, y: 46, width: 160, height: 40),
                CGRect(x: 16, y: 100, width: 34, height: 110), CGRect(x: 16, y: 226, width: 34, height: 160)]
        if safari {
            // Safari's toolbar, above the Finder window.
            pts += [CGRect(x: 20, y: 44, width: 52, height: 14), CGRect(x: 100, y: 42, width: 44, height: 24), CGRect(x: 170, y: 42, width: 72, height: 24),
                    CGRect(x: 300, y: 40, width: 420, height: 28), CGRect(x: 400, y: 46, width: 220, height: 16),
                    CGRect(x: 900, y: 42, width: 24, height: 24), CGRect(x: 940, y: 42, width: 24, height: 24), CGRect(x: 980, y: 42, width: 24, height: 24)]
            // The page below the Finder window.
            for k in 0..<4 { pts.append(CGRect(x: 40 + 240 * CGFloat(k), y: 560, width: 200, height: 110)) }
            for k in 0..<4 { pts.append(CGRect(x: 40 + 240 * CGFloat(k), y: 676, width: 180, height: 14)) }
            // Lines of text on the page, where it shows below and beside the Finder window.
            for r in 0..<textRows { for c in 0..<7 { pts.append(CGRect(x: 20 + 144 * CGFloat(c), y: 532 + 22 * CGFloat(r), width: 120, height: 14)) } }
        }
        // The Finder window: its toolbar, sidebar, icons with their names, and the status line.
        pts += [CGRect(x: 70, y: 104, width: 44, height: 20), CGRect(x: 140, y: 106, width: 130, height: 18), CGRect(x: 822, y: 102, width: 140, height: 24)]
        for k in 0..<8 { pts.append(CGRect(x: 560 + 32 * CGFloat(k), y: 104, width: 24, height: 20)) }
        for k in 0..<12 {
            pts.append(CGRect(x: 64, y: 152 + 28 * CGFloat(k), width: 16, height: 16))
            pts.append(CGRect(x: 86, y: 153 + 28 * CGFloat(k), width: 120, height: 14))
        }
        for r in 0..<3 { for c in 0..<8 {
            let ix = 262 + 86 * CGFloat(c), iy = 160 + 110 * CGFloat(r)
            pts.append(CGRect(x: ix, y: iy, width: 64, height: 64))
            pts.append(CGRect(x: ix - 12, y: iy + 68, width: 88, height: 14))
            pts.append(CGRect(x: ix - 12, y: iy, width: 88, height: 82))
        } }
        pts.append(CGRect(x: 240, y: 508, width: 360, height: 14))
        return pts.enumerated().map { i, r in
            ReplayJudge.Picture(rect: PixelRect(x: Int(r.minX * 2), y: Int(r.minY * 2), w: Int(r.width * 2), h: Int(r.height * 2)), id: 1 + i,
                                borderline: borderlineEvery > 0 && i % borderlineEvery == 1)
        }
    }

    /// A desktop of harmless noise, the same every run.
    static func baseImage() -> RGBAImage {
        var g = XorShift32(seed: 6)
        var px = [UInt8](repeating: 255, count: width * height * 4)
        var i = 0
        while i < px.count { let v = g.next(); px[i] = UInt8(v & 0xFF); px[i + 1] = UInt8(v >> 8 & 0xFF); px[i + 2] = UInt8(v >> 16 & 0xFF); i += 4 }
        return RGBAImage(width: width, height: height, pixels: px)
    }
}

/// One frame the capture sent with changed pixels: when, and where (frame pixels). `state`: what the changed blocks show
/// now (nil: something new; a number seen before: the same pixels as then, a change that goes back and forth).
/// `windows`: the window list from then on (a window opened, closed or moved); `add` and `remove`: pictures the finder
/// proposes from then on, and ones it no longer does (by `id`).
struct ReplayChange {
    var t: Double; var rects: [PixelRect]; var state: UInt64? = nil
    var windows: [WindowInfo]? = nil
    var add: [ReplayJudge.Picture] = []
    var remove: Set<Int> = []
    /// The page (`LiveReplay.page`) scrolled to this offset (page pixels): its area is the frame's change.
    var scrollTo: Int? = nil
    /// The page's canvas (`LiveReplay.canvas`) drew its next frame: its area is the frame's change.
    var canvasFrame = false
}

/// A page in a window that scrolls (run 7's scenario D): pictures and noise in page pixels, shown in `area` from an offset
/// down. A scroll moves every pixel and picture by exactly the offset's change, as a browser's scrolling does, so the
/// pipeline's motion finder sees it as it does live; pictures keep their keys as they move (the same pixels), and one cut
/// by the area's edge is another picture.
struct ReplayPage {
    static let firstID = 500_000
    var area: PixelRect
    var height: Int
    var pictures: [ReplayJudge.Picture]
    var seed: UInt64 = 0x5EED_0D

    /// Blocks of four thumbnails above six lines of twelve words (run 7's busy page: desktop-picture thumbnails and plain
    /// text; its finder proposed about 460 pictures in the scrolled area), every `borderlineEvery`-th picture borderline.
    static func thumbnails(area: PixelRect, height: Int, borderlineEvery: Int) -> ReplayPage {
        var rects: [PixelRect] = []
        var y = 40
        while y + 480 < height {
            for k in 0..<4 { rects.append(PixelRect(x: 40 + 460 * k, y: y, w: 400, h: 260)) }
            for l in 0..<6 { for w in 0..<12 { rects.append(PixelRect(x: 40 + 156 * w, y: y + 290 + 30 * l, w: 120, h: 24)) } }
            y += 480
        }
        let pics = rects.enumerated().map { i, r in
            ReplayJudge.Picture(rect: r, id: firstID + i, borderline: borderlineEvery > 0 && i % borderlineEvery == 1)
        }
        return ReplayPage(area: area, height: height, pictures: pics)
    }

    /// Scrolling up and down by `step` pixels a frame, `fps` frames a second, from `t0` to `t1` (the busy page bounced
    /// between its top and bottom by 3 CSS pixels every 33 ms).
    func scrolling(from t0: Double, to t1: Double, fps: Double = 30, step: Int = 6) -> [ReplayChange] {
        var out: [ReplayChange] = [], o = 0, d = step
        let bottom = height - area.h
        var t = t0
        while t < t1 {
            if o + d > bottom || o + d < 0 { d = -d }
            o += d
            out.append(ReplayChange(t: t, rects: [area], scrollTo: o))
            t += 1 / fps
        }
        return out
    }
}

/// A canvas animating in a window (run 7's scenario E): every frame new pixels over all of it, the pictures the finder
/// proposes in it changing with them.
struct ReplayCanvas {
    static let firstID = 700_000
    var area: PixelRect
    var frame = 0
}

/// Drives a pipeline through a replay, as the app does: frames reach a mailbox at their times and are judged one at a
/// time; a look that is still running holds the frames that come meanwhile (merged, as `FrameMailbox` merges them).
/// "Nothing changed" frames come `idlePerSecond` times a second (about 25 in the virtual Mac).
final class LiveReplay {
    let d = VMSixScreen.display
    let judge: ReplayJudge
    let p: DisplayPipeline
    let base: RGBAImage
    var img: RGBAImage
    var snap: WindowSnapshot
    var idlePerSecond = 25.0
    /// The pipeline's own real time per look on the machine running the replay (outside the fake judge), by kind of frame.
    var ownMsComplete: [Double] = [], ownMsIdle: [Double] = []
    /// Prints every judge call made from `traceFrom` to `traceTo` (debugging).
    var traceFrom = Double.infinity, traceTo = Double.infinity
    /// The pipeline's own time per look outside the judge (planning, comparing pixels, motion): measured live as the
    /// constant part of a look's time (about 13 ms for a look at a still screen, 50 ms for a frame with new pixels), with
    /// the sixth run's code. It is charged before the look's first call, so it counts against the look's time limit.
    var lookMs = 13.0, newPixelsMs = 50.0
    /// For looks that left every changed part out and made no call: their own time measured on the machine running the
    /// replay, times this (nil: charged `newPixelsMs` as any look). The virtual Mac's looks took about 2.7 times this
    /// Mac's (50 ms against 18.6 ms for a frame with new pixels, with the sixth run's code); a guess for these looks.
    var sampledLookScale: Double?
    var sampledLookMs: [Double] = []
    /// When the judging queue is free again.
    var freeAt = 0.0
    var mailbox = FrameMailbox()
    var lastArrival = 0.0
    var nextIdle = 0.0

    /// A place that must be covered from `since` on (a new picture): when a plan, early or final, first covered it.
    struct Watch { var rect: CGRect; var since: Double; var coveredAt: Double? }
    var watches: [Watch] = []
    /// Every final plan, with the time its look started.
    var onPlan: ((Double, CoverPlan) -> Void)?
    func check(_ plan: CoverPlan, at t: Double) {
        for i in watches.indices where watches[i].coveredAt == nil && watches[i].since <= t && plan.covers(watches[i].rect) {
            watches[i].coveredAt = t
        }
    }

    struct Record { var t: Double; var share: Double; var earlyShare: Double; var look: Bool; var calls: Int; var judgements: Int; var tokens: Int; var held: Int; var ms: Double; var largest: Double; var whole: String? }
    var records: [Record] = []
    var busyMs = 0.0

    init(windows: [WindowInfo], pictures: [ReplayJudge.Picture]) {
        judge = ReplayJudge(width: VMSixScreen.width, height: VMSixScreen.height, pictures: pictures)
        base = VMSixScreen.baseImage()
        img = base
        snap = WindowSnapshot(windows: windows, time: 0)
        p = DisplayPipeline(display: d, judger: judge, budgetShare: Register.JUDGEMENT_BUDGET, ignoredPIDs: [])
        p.clock = { [unowned judge] in judge.clockNs }
        p.stillLookPace = (Register.TICK, EnergyMode.full.lookEvery)
    }

    /// A page that scrolls (`ReplayChange.scrollTo`), and a canvas that animates (`ReplayChange.canvasFrame`).
    var page: ReplayPage?
    var canvas: ReplayCanvas?

    /// Shows the page at offset `s`: every pixel of its area from the page, and the pictures there where they now stand.
    func showPage(_ pg: ReplayPage, offset s: Int) {
        let a = pg.area, width = img.width
        img.pixels.withUnsafeMutableBufferPointer { px in
            for y in a.y..<a.maxY {
                let py = UInt64(y - a.y + s)
                var k = (y * width + a.x) * 4
                for x in 0..<a.w {
                    var z = (py << 16 | UInt64(x)) ^ pg.seed
                    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; z ^= z >> 31
                    px[k] = UInt8(truncatingIfNeeded: z); px[k + 1] = UInt8(truncatingIfNeeded: z >> 8); px[k + 2] = UInt8(truncatingIfNeeded: z >> 16)
                    k += 4
                }
            }
        }
        judge.setBlocks(a, state: 1 << 42 | UInt64(s))
        judge.pageView = (a, s)
        judge.pictures.removeAll { $0.id >= ReplayPage.firstID && $0.id < ReplayCanvas.firstID }
        for p in pg.pictures {
            let r = PixelRect(x: a.x + p.rect.x, y: a.y + p.rect.y - s, w: p.rect.w, h: p.rect.h)
            guard let c = r.intersection(a), min(c.w, c.h) >= 10 else { continue }
            var q = p
            q.rect = c
            q.version = (c.y - r.y) * 100_000 + (r.maxY - c.maxY)
            judge.pictures.append(q)
        }
    }

    /// The canvas's next frame: new pixels over all of it, and three pictures in it at new places (moving shapes).
    func nextCanvasFrame() {
        guard var cv = canvas else { return }
        cv.frame += 1
        canvas = cv
        paint(cv.area, state: nil)
        judge.pictures.removeAll { $0.id >= ReplayCanvas.firstID }
        for k in 0..<3 {
            let w = 160, h = 120
            let x = cv.area.x + (cv.frame * 7 + k * 300) % max(1, cv.area.w - w), y = cv.area.y + (cv.frame * 5 + k * 200) % max(1, cv.area.h - h)
            judge.pictures.append(ReplayJudge.Picture(rect: PixelRect(x: x, y: y, w: w, h: h), id: ReplayCanvas.firstID + cv.frame * 3 + k))
        }
    }

    /// The pipeline's rules before judging the same evidence once.
    var rulesBeforeJudgeOnce: Bool {
        get { p.rulesBeforeJudgeOnce }
        set { p.rulesBeforeJudgeOnce = newValue }
    }
    /// The judge's sharing of identical entries (`Detector.sharesIdenticalEntries`; off, as in the app).
    var sharesIdenticalEntries: Bool {
        get { judge.sharesIdenticalEntries }
        set { judge.sharesIdenticalEntries = newValue }
    }
    /// Step 3b's calls in each look (`DisplayPipeline.lastRechecks`), with the look's time.
    var rechecks: [(t: Double, calls: [DisplayPipeline.RecheckCall])] = []

    var map: CaptureMap {
        CaptureMap(displayBounds: d.bounds, contentRect: CGRect(origin: .zero, size: d.bounds.size), contentScale: 1, scaleFactor: 2,
                   pixelWidth: img.width, pixelHeight: img.height)!
    }

    /// Paints `state` into `r` (0: the starting screen) and tells the judge.
    func paint(_ r: PixelRect, state: UInt64?) {
        let s = state ?? (1 << 40 | judge.serialChange + 1)
        guard let c = r.clamped(width: img.width, height: img.height), c.w > 0, c.h > 0 else { return }
        for y in c.y..<c.maxY {
            let row = (y * img.width + c.x) * 4
            for k in 0..<(c.w * 4) where k % 4 != 3 {
                img.pixels[row + k] = s == 0 ? base.pixels[row + k] : base.pixels[row + k] ^ UInt8(truncatingIfNeeded: (s &* 0x9E3779B1) >> UInt64(8 * (k % 4)) | 1)
            }
        }
        judge.change(r, state: s == 0 ? 0 : s)
    }

    func frame(_ status: FrameStatus, dirty: [PixelRect]?, at t: Double) -> CapturedFrame {
        status == .idle
            ? CapturedFrame(display: d, status: .idle, image: nil, map: nil, dirty: [], time: t)
            : CapturedFrame(display: d, status: .complete, image: img, map: map, dirty: dirty, time: t)
    }

    /// Judges the frame waiting, starting at `t`.
    func judgeWaiting(at t: Double) {
        guard let f = mailbox.take() else { return }
        if f.status == .complete { judge.newFrame() }
        judge.now = t
        let c0 = judge.clockNs, j0 = judge.judgements, calls0 = judge.calls
        let runs0 = p.runSerial
        // The pipeline's own time, before the first call (where it mostly goes: the window split, comparing pixels, motion).
        judge.lookOverheadMs = f.status == .complete ? newPixelsMs : lookMs
        var earlyMax = 0.0
        judge.trace = t >= traceFrom && t < traceTo
        if judge.trace { print(String(format: "  look %.3f %@ tok %.1f", t, f.status == .complete ? "complete" : "idle", p.bucket.tokens)) }
        let real0 = DispatchTime.now().uptimeNanoseconds, judgeReal0 = judge.realNs
        defer {
            if p.runSerial != runs0 {
                let own = Double(DispatchTime.now().uptimeNanoseconds - real0 - (judge.realNs - judgeReal0)) / 1e6
                if f.status == .complete { ownMsComplete.append(own) } else { ownMsIdle.append(own) }
            }
        }
        let plan = p.process(f, snapshot: snap, now: t, provisional: { e in
            earlyMax = max(earlyMax, LiveReplay.share(e))
            self.check(e, at: t + Double(self.judge.clockNs - c0) / 1e9)
        })
        let look = p.runSerial != runs0
        if look { rechecks.append((t, p.lastRechecks)) }
        var ms = Double(judge.clockNs - c0) / 1e6
        // A look that made no call still took its own time; a frame that made no look took none. A look that left every
        // changed part out (`PipelineTimings.sampledOut`) and made no call skipped the finder and the motion search: it is
        // charged its own time measured here, scaled by `sampledLookScale`, when that is set.
        let sampledOnly = look && judge.calls == calls0 && p.lastTimings.sampledOut > 0
        if look, sampledOnly, let k = sampledLookScale {
            let own = Double(DispatchTime.now().uptimeNanoseconds - real0 - (judge.realNs - judgeReal0)) / 1e6
            ms += own * k
            sampledLookMs.append(own)
        } else if look { ms += judge.lookOverheadMs }
        judge.lookOverheadMs = 0
        busyMs += ms
        freeAt = t + ms / 1000
        check(plan, at: freeAt)
        onPlan?(t, plan)
        let largest = plan.wholeDisplay != nil ? 1 : (plan.items.map { Double($0.rect.width * $0.rect.height) }.max() ?? 0) / (1024 * 768)
        records.append(Record(t: t, share: LiveReplay.share(plan), earlyShare: max(earlyMax, LiveReplay.share(plan)), look: look,
                              calls: judge.calls - calls0, judgements: judge.judgements - j0, tokens: Int(p.bucket.tokens),
                              held: p.held.count, ms: ms, largest: largest, whole: plan.wholeDisplay.map { "\($0)" }))
    }

    /// The first frame: complete, everything new.
    func start(at t: Double = 0) {
        mailbox.offer(frame(.complete, dirty: nil, at: t))
        judgeWaiting(at: t)
        nextIdle = t + 1 / idlePerSecond
    }

    /// Runs until `until`, sending the changes due by then at their times and "nothing changed" frames in between.
    func run(until: Double, changes: [ReplayChange] = []) {
        var queue = changes.filter { $0.t < until }.sorted { $0.t < $1.t }
        while true {
            let nextChange = queue.first?.t ?? .infinity
            let arrival = min(nextChange, nextIdle)
            // The judging queue takes the frame waiting as soon as it is free, before the next frame comes.
            if !mailbox.isEmpty && freeAt <= arrival { judgeWaiting(at: max(freeAt, lastArrival)); continue }
            guard arrival < until else { break }
            lastArrival = arrival
            if nextChange <= nextIdle {
                let c = queue.removeFirst()
                if let w = c.windows { snap = WindowSnapshot(windows: w, time: arrival) }
                judge.pictures.removeAll { c.remove.contains($0.id) }
                judge.pictures += c.add
                // A flagged picture must be covered from when its frame comes.
                for a in c.add where a.flagged {
                    watches.append(Watch(rect: CGRect(x: CGFloat(a.rect.x) / 2, y: CGFloat(a.rect.y) / 2, width: CGFloat(a.rect.w) / 2,
                                                      height: CGFloat(a.rect.h) / 2), since: arrival))
                }
                if let o = c.scrollTo, let pg = page { showPage(pg, offset: o) }
                else if c.canvasFrame { nextCanvasFrame() }
                else { for r in c.rects { paint(r, state: c.state) } }
                mailbox.offer(frame(.complete, dirty: c.rects, at: arrival))
            } else {
                mailbox.offer(frame(.idle, dirty: [], at: arrival))
                nextIdle += 1 / idlePerSecond
            }
            if freeAt <= arrival { judgeWaiting(at: arrival) }
        }
        lastArrival = until
    }

    /// Settles the screen as it starts: judged with a budget large enough that every cover lifts and every picture is
    /// remembered as clean (as after a long still spell), then the register's budget again. The measurements start after.
    @discardableResult
    func settle(limit: Double = 900) -> Double {
        p.setBudgetShare(100_000)
        start()
        var t = 0.0
        while t < limit {
            t += 5
            run(until: t)
            if p.held.isEmpty && p.pending.isEmpty && p.dueAgain.isEmpty && (records.last?.share ?? 1) == 0 { break }
        }
        p.setBudgetShare(Register.JUDGEMENT_BUDGET)
        records = []; busyMs = 0
        judge.judgements = 0; judge.calls = 0; judge.judgementsAgain = 0; judge.judgementsFresh = 0
        return t
    }

    /// Judgements a second over `from`..`to`, as a share of one core at the replay's cost per judgement (the CPU the
    /// judging takes, models only).
    func judgingCPU(_ from: Double, _ to: Double) -> Double {
        Double(records.filter { $0.t >= from && $0.t < to }.map(\.judgements).reduce(0, +)) / (to - from) * judge.msPerJudgement / 1000
    }

    /// The share of the display a plan hides (whole: 1), on an 8-point grid, as the lab log counts it.
    static func share(_ plan: CoverPlan) -> Double {
        if plan.wholeDisplay != nil { return 1 }
        let b = plan.display.bounds, step: CGFloat = 8
        let cols = Int((b.width / step).rounded(.up)), rows = Int((b.height / step).rounded(.up))
        guard !plan.items.isEmpty else { return 0 }
        var grid = [Bool](repeating: false, count: cols * rows)
        for it in plan.items {
            let r = it.rect
            // Cells whose centres lie inside the rectangle (as `CGRect.contains`: min edge in, max edge out).
            let i0 = max(0, Int(((r.minX - b.minX) / step - 0.5).rounded(.up))), i1 = min(cols - 1, Int(((r.maxX - b.minX) / step - 0.5).rounded(.up)) - 1)
            let j0 = max(0, Int(((r.minY - b.minY) / step - 0.5).rounded(.up))), j1 = min(rows - 1, Int(((r.maxY - b.minY) / step - 0.5).rounded(.up)) - 1)
            guard i0 <= i1, j0 <= j1 else { continue }
            for j in j0...j1 { for i in i0...i1 { grid[j * cols + i] = true } }
        }
        let hit = grid.reduce(0) { $0 + ($1 ? 1 : 0) }
        return Double(hit) / Double(cols * rows)
    }

    /// The share hidden by the last plan at or before `t`.
    func shareAt(_ t: Double) -> Double { records.last { $0.t <= t }?.share ?? 1 }
    /// The first time from `from` on at which nothing was drawn (and stayed so until `to`, if given).
    func clearFrom(_ from: Double, to: Double? = nil) -> Double? {
        let r = records.filter { $0.t >= from && $0.t <= (to ?? .infinity) }
        guard let lastCovered = r.lastIndex(where: { $0.share > 0 }) else { return r.first?.t }
        return lastCovered + 1 < r.count ? r[lastCovered + 1].t : nil
    }
    /// Per window of `step` seconds from `from` to `to`: the largest and last share, looks a second, judgements a second,
    /// judge calls a second, mean bucket, and the judging queue's busy share.
    func bins(_ from: Double, _ to: Double, step: Double = 10) -> [String] {
        var out: [String] = []
        var a = from
        while a < to {
            let r = records.filter { $0.t >= a && $0.t < a + step }
            let looks = r.filter(\.look)
            out.append(String(format: "%5.0f: max %.3f last %.3f | looks/s %.1f jd/s %.1f calls/s %.1f tok %.0f busy %.0f%% held %d",
                              a, r.map(\.share).max() ?? 0, r.last?.share ?? 0, Double(looks.count) / step,
                              Double(r.map(\.judgements).reduce(0, +)) / step, Double(r.map(\.calls).reduce(0, +)) / step,
                              looks.isEmpty ? 0 : Double(looks.map(\.tokens).reduce(0, +)) / Double(looks.count),
                              r.map(\.ms).reduce(0, +) / step / 10, r.last?.held ?? 0))
            a += step
        }
        return out
    }
}
