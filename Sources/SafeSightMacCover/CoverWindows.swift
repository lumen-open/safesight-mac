// SPDX-License-Identifier: Apache-2.0
// Drawing the covers (chapter 05, section 5.4). Two forms share one geometry (CoverLayout):
// - the cover canvas (default): one transparent, click-through, always-on-top panel per display that
//   holds every cover on it, all changed in one transaction;
// - per-window overlays (the written pivot of ST-032): one click-through panel per cover.
// Covers are plain: no logo, no product name, no word about what is under them. Whole-window and
// whole-display covers carry one line, the way out (WayOutArt.swift). Covers never take the keyboard or a
// click, never become key or main, stay out of window cycling and are hidden from assistive tools, so
// ⌘W, ⌘[ and clicks always reach the app underneath.
import AppKit
import SafeSightMacCore
import SafeSightMacWatcher
import QuartzCore

public enum CoverLevels {
    /// The canvas sits above full-screen apps, the menu bar, menus, the Dock, notifications, screen-saver-level and
    /// assistive-technology windows, and safely below the lock screen (`CoverLevel.canvas`). Not specified in the
    /// register; ST-032 checks it per surface on a test Mac. A window of another app at or above it, over a cover, covers
    /// the display whole (`DisplayPipeline.canvasLevel`).
    public static let canvas = NSWindow.Level(rawValue: CoverLevel.canvas)
    /// The app's own windows, its menu and the repair card sit one level above the canvas (SD-229).
    public static let appAbove = NSWindow.Level(rawValue: CoverLevel.appAbove)
    /// The plain cover behind a password prompt's hole sits one level below the prompt (`CoverLevel.behindPrompt`).
    public static let behindPrompt = NSWindow.Level(rawValue: CoverLevel.behindPrompt)
}

/// When a password prompt's hole may open: only once the plain cover behind it is on screen. A hole is drawn in two
/// steps: first its backing is ordered in and drawn while the covers still cover the hole's rectangle; only a later
/// drawing, once that exact backing was drawn, cuts the hole. A hole that moves or changes size is a new hole: covered
/// again until its backing stands at its new place. Pure, so it is tested without windows.
public struct HoleGate: Sendable {
    public struct Hole: Hashable, Sendable {
        public var display: UInt32, rect: CGRect
        public init(display: UInt32, rect: CGRect) { self.display = display; self.rect = rect }
        public func hash(into h: inout Hasher) {
            h.combine(display); h.combine(rect.minX); h.combine(rect.minY); h.combine(rect.width); h.combine(rect.height)
        }
    }
    /// Holes whose backing was drawn by an earlier drawing and is still up.
    public private(set) var backed: Set<Hole> = []
    public init() {}

    /// Every hole the plans ask for (each has its backing).
    public static func holes(_ plans: [CoverPlan]) -> [Hole] {
        plans.flatMap { p in CoverLayout.behindPromptRects(p).map { Hole(display: p.display.id, rect: $0) } }
    }

    /// The holes that cut a cover (`CoverLayout.cuttingPromptRects`): only these wait for their backing, are checked
    /// against the window list and are watched. A hole that cuts nothing changes nothing on screen but its backing.
    public static func cuttingHoles(_ plans: [CoverPlan]) -> [Hole] {
        plans.flatMap { p in CoverLayout.cuttingPromptRects(p).map { Hole(display: p.display.id, rect: $0) } }
    }

    /// The plans as they may be drawn now: a hole whose backing was not drawn before stays covered (taken out of a
    /// whole-display cover's holes; a plain cover over it otherwise), and still has its backing drawn.
    public func gate(_ plans: [CoverPlan]) -> (plans: [CoverPlan], heldBack: Bool) {
        var held = false
        let out = plans.map { plan -> CoverPlan in
            var p = plan
            let closed = CoverLayout.cuttingPromptRects(plan).filter { !backed.contains(Hole(display: plan.display.id, rect: $0)) }
            guard !closed.isEmpty else { return p }
            held = true
            if p.wholeDisplay != nil {
                p.promptHoles = p.promptHoles.filter { r in !closed.contains { $0 == r.intersection(plan.display.bounds) } }
            } else {
                p.items += closed.map { CoverItem(rect: $0, kind: .plain) }
            }
            return p
        }
        return (out, held)
    }

    /// The backings drawn now (and only these) count as up for the next drawing.
    public mutating func drew(_ holes: Set<Hole>) { backed = holes }

    /// The plans with every hole that cuts a cover closed that the window list read now does not hold
    /// (`PasswordPrompt.holeStillOpen`): the prompt went, moved or changed size, another window took its place, a window
    /// came in front of it or behind it, or the list could not be read (`windows` nil or unreadable). A closed hole is
    /// taken out of the plan, so its backing is no longer wanted, and is covered: by the whole-display cover around it, or
    /// by a plain cover of its own. A hole that cuts no cover (`PromptFrame.uncut`) is left as it is: closing it would
    /// only cover the prompt. Plans without a cutting hole are untouched.
    public static func confirm(_ plans: [CoverPlan], windows: WindowSnapshot?, ignoring: Set<Int32>) -> [CoverPlan] {
        plans.map { plan in
            let cutting = CoverLayout.cuttingPromptRects(plan)
            guard !cutting.isEmpty else { return plan }
            let failed = plan.promptHoles.filter { r in
                guard cutting.contains(r.intersection(plan.display.bounds)) else { return false }
                guard let windows else { return true }
                return !plan.promptFrames.contains { PasswordPrompt.holeStillOpen(r, of: $0, display: plan.display.bounds, in: windows, ignoring: ignoring) }
            }
            guard !failed.isEmpty else { return plan }
            var p = plan
            p.promptHoles = plan.promptHoles.filter { !failed.contains($0) }
            p.promptFrames = plan.promptFrames.compactMap { f in
                var f = f
                f.holes = f.holes.filter { !failed.contains($0) }
                f.uncut = f.uncut.filter { !failed.contains($0) }
                return f.holes.isEmpty ? nil : f
            }
            if p.wholeDisplay == nil { p.items += failed.map { CoverItem(rect: $0, kind: .plain) } }
            return p
        }
    }
}

/// Whether the window server shows a backing as the hole needs it, read from its own entry in the window list (not from
/// what AppKit was asked for: an ordered-in window can still be fading or growing into place there): on screen, at the
/// backing's level, at full opacity, and covering the whole hole (global points). Anything missing or unreadable is no.
public enum BackingCheck {
    public static func stands(_ info: [String: Any]?, covering hole: CGRect) -> Bool {
        guard let info, hole.hasArea,
              (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true,
              (info[kCGWindowLayer as String] as? NSNumber)?.intValue == CoverLevel.behindPrompt,
              let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha.isFinite, alpha >= 1,
              let b = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: b as CFDictionary)
        else { return false }
        return bounds.contains(hole)
    }

    /// The window server's entry for one of this app's windows, or nil.
    public static func info(_ windowNumber: Int) -> [String: Any]? {
        guard windowNumber > 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowNumber)) as? [[String: Any]]
        else { return nil }
        return list.first { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == windowNumber }
    }
}

/// One plain cover behind a password prompt: a click-through panel below the prompt's level (`CoverPanel` in the app; a
/// stand-in in tests, so the order of drawing can be checked without windows).
@MainActor
protocol BackingPanel: AnyObject {
    /// Puts the panel at `frame` (Cocoa points), draws it plain and opaque and orders it in, with no animation. True
    /// only when it then stands at exactly that frame and the window server shows it covering `hole` (global points)
    /// at full opacity (`stands`).
    func place(_ frame: CGRect, covering hole: CGRect, theme: CoverTheme) -> Bool
    /// True while the window server shows it on screen, at full opacity, covering all of `hole` (`BackingCheck`).
    func stands(covering hole: CGRect) -> Bool
    func hide()
}

extension CoverPanel: BackingPanel {
    func place(_ frame: CGRect, covering hole: CGRect, theme: CoverTheme) -> Bool {
        if level != CoverLevels.behindPrompt { level = CoverLevels.behindPrompt }
        // Opaque, at full opacity, and never animated in or out (`CoverPanel.make`): AppKit's own animation fades and
        // grows a window into place, and the window server shows it see-through and smaller meanwhile.
        if animationBehavior != .none { animationBehavior = .none }
        if alphaValue != 1 { alphaValue = 1 }
        if !isOpaque { isOpaque = true }
        let fill = NSColor(cgColor: theme.cover.cg()) ?? .black
        if backgroundColor != fill { backgroundColor = fill }
        if self.frame != frame { setFrame(frame, display: false) }
        // Without a layer nothing is drawn: the hole then stays covered.
        guard let root = contentView?.layer else { return false }
        root.frame = CGRect(origin: .zero, size: frame.size)
        root.sublayers = [LayerFactory.layer(root.frame, .plain, theme)]
        orderFrontRegardless()
        display()
        return isVisible && self.frame == frame && stands(covering: hole)
    }

    func stands(covering hole: CGRect) -> Bool { isVisible && BackingCheck.stands(serverInfo(windowNumber), covering: hole) }

    func hide() { orderOut(nil) }
}

/// The plain covers drawn behind password prompts (`CoverPlan.promptHoles`), one panel per hole, below the prompt's
/// level, so the prompt shows over it and nothing behind the prompt shows through it. Shared by both forms. The order of
/// drawing is what keeps a hole from ever showing without its backing:
/// - every drawing first reads the window list (`windows`) and closes each hole its prompt no longer holds
///   (`HoleGate.confirm`): a plan can come from a window list read well before, and a hole never stays open for a
///   prompt that went;
/// - opening: the backing is drawn first, the covers still over the hole; the hole is cut only on a later drawing,
///   once the window server showed that backing at exactly its place, opaque, on two drawings in a row (`HoleGate`,
///   `BackingPanel.stands`); a plan held back is drawn again on the next turn of the main loop;
/// - while a hole is cut, the window list and its backing are looked at again every `watchEvery`, and the covers are
///   drawn again at once if either fails;
/// - closing or moving: the covers are drawn first (the hole covered, or cut at its new place only once that place has
///   its own backing), and the backing of a hole that went is taken down only on the next turn of the main loop;
/// - each hole keeps its own panel for as long as it lasts, so two holes never swap panels while either is cut.
@MainActor
final class BehindPrompt {
    private var assigned: [HoleGate.Hole: BackingPanel] = [:]
    private var spare: [BackingPanel] = []
    private var gate = HoleGate()
    private var serial = 0
    typealias Turn = @MainActor () -> Void
    private let make: @MainActor () -> BackingPanel
    private let nextTurn: @MainActor (@escaping Turn) -> Void
    private let toCocoa: @MainActor (CGRect) -> CGRect
    private let later: @MainActor (TimeInterval, @escaping Turn) -> Void
    /// The window list now, read only when a plan has a hole. Nil (or unreadable): no hole opens.
    private let windows: @MainActor () -> WindowSnapshot?
    private let watchLater: @MainActor (TimeInterval, @escaping Turn) -> Void
    /// Sends what was just drawn to the screen (`CATransaction.flush`): the covers over a hole that closed are committed
    /// before its backing is taken down on the next turn of the main loop.
    private let flush: @MainActor () -> Void
    /// This app's own windows (the covers, the backings): never the prompt, never in front of it.
    private let ownPIDs: Set<Int32>
    /// Tries left, for a backing that could not be drawn, before the next change on screen: a few, further apart each
    /// time (0.25, 0.5, 1 and 2 seconds), never a tight loop. Back to the full count once every backing is up.
    static let retries = 4
    private var retriesLeft = BehindPrompt.retries
    private var retryPending = false
    /// The latest plans: a retry draws these, not the ones it was scheduled with.
    private var latest: [CoverPlan] = []
    /// How the latest plans are drawn again (the presenter's own `apply`).
    private var redraw: (([CoverPlan]) -> Void)?
    /// The holes cut in covers by the last drawing (holes that cut no cover are not counted).
    private(set) var cut: Set<HoleGate.Hole> = []
    #if SAFESIGHTMAC_LAB
    /// Lab only: told after every drawing, the presenter's own redraws included, which holes that cut a cover it opened
    /// and which it kept covered. Changes nothing that is drawn.
    var onDrew: ((HolesDrawn) -> Void)?
    #endif
    /// How often a cut hole's prompt and backing are looked at again between drawings: 20 times a second, only while
    /// a hole actually cuts a cover (a prompt on a screen with nothing covered around it is not watched).
    static let watchEvery: TimeInterval = 0.05
    private var watchPending = false

    init(make: @escaping @MainActor () -> BackingPanel = { CoverPanel.make(frame: CGRect(x: 0, y: 0, width: 1, height: 1)) },
         nextTurn: @escaping @MainActor (@escaping Turn) -> Void = { f in DispatchQueue.main.async { MainActor.assumeIsolated { f() } } },
         toCocoa: @escaping @MainActor (CGRect) -> CGRect = { CoordinateSpace.toCocoa($0, primaryHeight: CoverCanvas.primaryHeight) },
         later: @escaping @MainActor (TimeInterval, @escaping Turn) -> Void = { d, f in
             DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { f() } } },
         windows: @escaping @MainActor () -> WindowSnapshot? = { nil },
         watchLater: @escaping @MainActor (TimeInterval, @escaping Turn) -> Void = { d, f in
             DispatchQueue.main.asyncAfter(deadline: .now() + d) { MainActor.assumeIsolated { f() } } },
         ownPIDs: Set<Int32> = [getpid()],
         flush: @escaping @MainActor () -> Void = { CATransaction.flush() }) {
        self.make = make; self.nextTurn = nextTurn; self.toCocoa = toCocoa; self.later = later
        self.windows = windows; self.watchLater = watchLater; self.ownPIDs = ownPIDs; self.flush = flush
    }

    /// The plans with every cutting hole closed that the window list read now does not hold. The list is read only when
    /// a plan has a hole that cuts a cover.
    private func confirmed(_ plans: [CoverPlan]) -> [CoverPlan] {
        guard plans.contains(where: { !CoverLayout.cuttingPromptRects($0).isEmpty }) else { return plans }
        return HoleGate.confirm(plans, windows: windows(), ignoring: ownPIDs)
    }

    /// Draws the backings `plans` want, then the covers by `draw`, with every hole still closed whose backing was not up
    /// before this drawing, or whose prompt the window list read now does not hold; then, on the next turn of the main
    /// loop, takes down the backings of holes that went and draws `plans` again by `again` if a hole was held back
    /// (unless newer plans came first).
    func apply(_ incoming: [CoverPlan], theme: CoverTheme, draw: ([CoverPlan]) -> Void, again: @escaping ([CoverPlan]) -> Void) {
        serial += 1
        latest = incoming
        redraw = again
        let plans = confirmed(incoming)
        let wanted = HoleGate.holes(plans)
        let cutting = Set(HoleGate.cuttingHoles(plans))
        for h in wanted where assigned[h] == nil { assigned[h] = spare.popLast() ?? make() }
        var up: Set<HoleGate.Hole> = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Backings of holes still wanted only; those of holes that went stay where they are until the covers are drawn.
        // Each backing is at least as large as its hole (rounded outward to whole points).
        for h in wanted where assigned[h]?.place(toCocoa(h.rect.integral), covering: h.rect, theme: theme) == true { up.insert(h) }
        CATransaction.commit()
        // A hole opens only when its backing was up before this drawing and still is.
        gate.drew(gate.backed.intersection(up))
        let open = gate.backed
        let (plansNow, _) = gate.gate(plans)
        draw(plansNow)
        cut = open.intersection(cutting)
        #if SAFESIGHTMAC_LAB
        if let onDrew {
            // Asked for by the plans as they came, the holes the window list closed included.
            onDrew(HolesDrawn(cut: cut, shut: cutting.union(HoleGate.cuttingHoles(incoming)).subtracting(cut)))
        }
        #endif
        gate.drew(up)
        if !cut.isEmpty { watch() }
        // Drawn again only for a cutting hole held back whose backing is up now (it opens then); one whose backing could
        // not be drawn stays covered, and is not retried in a loop. A hole that cuts nothing holds nothing back.
        let held = up.contains { cutting.contains($0) && !open.contains($0) }
        // A backing that could not be drawn: its hole stays covered, and the same plans are tried again a few times
        // (so an idle screen recovers without waiting for a change), then no more until the next plans.
        if wanted.allSatisfy(up.contains) {
            retriesLeft = Self.retries
        } else if retriesLeft > 0, !retryPending {
            let delay = 0.25 * Double(1 << (Self.retries - retriesLeft))
            retriesLeft -= 1
            retryPending = true
            later(delay) { [weak self] in
                guard let self else { return }
                self.retryPending = false
                again(self.latest)
            }
        }
        let going = Set(assigned.keys).subtracting(wanted)
        guard held || !going.isEmpty else { return }
        // The covers just drawn reach the screen before any backing comes down.
        if !going.isEmpty { flush() }
        let mine = serial
        nextTurn { [weak self] in
            guard let self, self.serial == mine else { return }
            self.takeDown(keeping: Set(wanted))
            if held { again(plans) }
        }
    }

    /// While a hole is cut: every `watchEvery`, the window list is read again and each cut hole's backing is looked at;
    /// if the prompt no longer holds a cut hole (it went, say) or its backing no longer stands, the latest plans are drawn
    /// again at once, which closes it.
    private func watch() {
        guard !watchPending else { return }
        watchPending = true
        watchLater(Self.watchEvery) { [weak self] in
            guard let self else { return }
            self.watchPending = false
            guard !self.cut.isEmpty else { return }
            let still = Set(HoleGate.holes(self.confirmed(self.latest)))
            let fine = self.cut.allSatisfy { h in still.contains(h) && self.assigned[h]?.stands(covering: h.rect) == true }
            if fine { self.watch() } else { self.redraw?(self.latest) }
        }
    }

    /// Takes down every backing whose hole is not in `keeping` (the covers over it are drawn by now).
    private func takeDown(keeping: Set<HoleGate.Hole>) {
        for (h, panel) in assigned where !keeping.contains(h) {
            panel.hide()
            assigned[h] = nil
            spare.append(panel)
        }
    }

    /// After every cover is gone.
    func removeAll() {
        serial += 1
        latest = []
        cut = []
        #if SAFESIGHTMAC_LAB
        onDrew?(HolesDrawn())
        #endif
        takeDown(keeping: [])
        gate.drew([])
    }
}

public enum CoverForm: String, Sendable {
    case canvas, overlays
    /// `SAFESIGHTMAC_COVER_FORM=overlays` selects the pivot form; the canvas is the default.
    public static var current: CoverForm {
        ProcessInfo.processInfo.environment[Identifiers.Switch.coverForm] == "overlays" ? .overlays : .canvas
    }
}

/// What the Testing edition adds to covers: its line (AppText.testingLine), on every cover that carries the way
/// out, on any cover that hides at least half of its display, and, when smaller covers together hide half of it,
/// on the largest of them that has room, so that covers big enough to be in the way never stand without saying
/// how to quit. The release edition adds nothing: its picture covers stay wordless.
public enum CoverNotice: Equatable, Sendable {
    /// `shortcut`: whether ⌃⌥⌘Q is this copy's; without it the line says to quit from the menu bar icon.
    case testing(shortcut: Bool)

    /// A cover hiding at least this share of its display carries the line even over a picture.
    public static let bigShare: CGFloat = 0.5
}

#if SAFESIGHTMAC_LAB
/// Lab only: the password-prompt holes one drawing asked to cut in covers: those it cut (the prompt in sight) and those it kept
/// covered (waiting for their backing, or closed because the window list no longer held the prompt). For lab logging.
public struct HolesDrawn: Equatable, Sendable {
    public var cut: Set<HoleGate.Hole> = []
    public var shut: Set<HoleGate.Hole> = []
    public init(cut: Set<HoleGate.Hole> = [], shut: Set<HoleGate.Hole> = []) { self.cut = cut; self.shut = shut }

    /// One display's field: `-` when it asked for no hole, else each hole as `cut@x,y,w,h` or `shut@x,y,w,h`.
    public func field(display: UInt32) -> String {
        func rect(_ r: CGRect) -> String { String(format: "%.0f,%.0f,%.0f,%.0f", r.minX, r.minY, r.width, r.height) }
        let order: (HoleGate.Hole, HoleGate.Hole) -> Bool = { ($0.rect.minX, $0.rect.minY) < ($1.rect.minX, $1.rect.minY) }
        let c = cut.filter { $0.display == display }.sorted(by: order).map { "cut@" + rect($0.rect) }
        let s = shut.filter { $0.display == display }.sorted(by: order).map { "shut@" + rect($0.rect) }
        return c.isEmpty && s.isEmpty ? "-" : (c + s).joined(separator: ";")
    }
}
#endif

@MainActor
public protocol CoverPresenter: AnyObject {
    /// Applies one plan per display. Displays without a plan lose their covers.
    func apply(_ plans: [CoverPlan])
    /// The update handed over is exactly the last one applied (`DrawGate`): what is on screen is checked against it again
    /// and put right where it is not (a canvas the system hid, a canvas whose frame, scale, theme or menu bar height no
    /// longer matches, a canvas due to be brought to the front of its level), as `apply` with the same plans did, without
    /// counting as an update drawn.
    func keepUp()
    func removeAll()
    /// What the covers carry besides the way out (the Testing edition's line), or nil.
    var notice: CoverNotice? { get set }
    #if SAFESIGHTMAC_LAB
    /// Lab only: told after every drawing, its own redraws included, which password-prompt holes it cut.
    var onHolesDrawn: ((HolesDrawn) -> Void)? { get set }
    #endif
}

extension CoverPresenter {
    public func keepUp() {}
    #if SAFESIGHTMAC_LAB
    public var onHolesDrawn: ((HolesDrawn) -> Void)? { get { nil } set {} }
    #endif
}

/// A panel that can never take focus.
final class CoverPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    /// Where a backing reads the window server's entry for itself (`BackingCheck.info`; a stand-in in tests).
    var serverInfo: (Int) -> [String: Any]? = BackingCheck.info

    static func make(frame: CGRect) -> CoverPanel {
        let p = CoverPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        // Never animated: AppKit's default animation fades and grows a window in when it is ordered in, and fades and
        // shrinks it out, and the window server shows it see-through and smaller meanwhile.
        p.animationBehavior = .none
        p.ignoresMouseEvents = true
        p.level = CoverLevels.canvas
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.isExcludedFromWindowsMenu = true
        p.isRestorable = false
        p.title = ""
        p.setAccessibilityElement(false)
        p.setAccessibilityRole(.unknown)
        let v = NSView(frame: CGRect(origin: .zero, size: frame.size))
        v.wantsLayer = true
        v.layer = CALayer()
        v.layer?.masksToBounds = true
        v.setAccessibilityElement(false)
        p.contentView = v
        return p
    }
}

extension CoverDrawing {
    /// A cover window exactly as the cover layer makes it, for the lab harness's check that a process's covers go
    /// when it ends (`safesightmac-harness vanish`). The harness keeps it invisible and off every display.
    @MainActor public static func coverWindowForLifetimeCheck(frame: CGRect) -> NSPanel { CoverPanel.make(frame: frame) }
}

/// The canvas's layers for one plan, built without any window. The canvas form uses it, and the lab
/// harness's bench times it on a detached layer (no window, nothing drawn on a screen); the harness also
/// renders it into its frames.
public enum CoverDrawing {
    public static func layers(for plan: CoverPlan, theme: CoverTheme = .light, scale: CGFloat = 2, menuBar: CGFloat = 0,
                              notice: CoverNotice? = nil) -> [CALayer] {
        let d = plan.display.bounds
        return layers(for: CoverLayout.layerPieces(plan, menuBar: menuBar), theme: theme, scale: scale, notice: notice,
                      displayArea: d.width * d.height)
    }

    /// Every cover, then every line on top (each line lies inside its own cover, with room to spare): the way out
    /// on whole-window and whole-display covers, and with a `notice`, the Testing line under it, and on any cover
    /// that hides at least `CoverNotice.bigShare` of `displayArea`.
    public static func layers(for pieces: [CoverPiece], theme: CoverTheme, scale: CGFloat, notice: CoverNotice? = nil,
                              displayArea: CGFloat? = nil, testingLineOn: Set<Int>? = nil) -> [CALayer] {
        let covers: [CALayer] = pieces.map { LayerFactory.layer($0.frame, $0.kind, theme) }
        let hosts = testingLineOn ?? testingLineHosts(pieces, notice: notice, displayArea: displayArea, theme: theme, scale: scale)
        var lines: [CALayer] = []
        for (i, p) in pieces.enumerated() {
            let way = p.wayOut.flatMap { WayOutArt.layer(on: p.frame, placement: $0, theme: theme, scale: scale) }
            if let way { lines.append(way) }
            guard case let .testing(shortcut)? = notice, hosts.contains(i) else { continue }
            if let t = WayOutArt.testingLayer(on: p.frame, placement: p.wayOut ?? .centre, under: way, shortcut: shortcut,
                                              theme: theme, scale: scale) {
                lines.append(t)
            }
        }
        return covers + lines
    }

    /// Which of a display's cover pieces carries the Testing line (see `CoverNotice`): one piece per display at most, so
    /// lines never stack (several overlapping covers each hiding half a display drew two to four pills on top of one
    /// another on a real screen). The whole-display cover when there is one; otherwise the largest piece with the way out
    /// or hiding `CoverNotice.bigShare` of the display that has room for the line; otherwise, when the pieces together
    /// hide that much, the largest piece that has room. None without a notice.
    public static func testingLineHosts(_ pieces: [CoverPiece], notice: CoverNotice?, displayArea: CGFloat?,
                                        theme: CoverTheme, scale: CGFloat) -> Set<Int> {
        guard case let .testing(shortcut)? = notice else { return [] }
        if let whole = pieces.indices.first(where: { pieces[$0].wayOut == .belowCard }) { return [whole] }
        let areas = pieces.map { $0.frame.width * $0.frame.height }
        let big = displayArea.map { $0 > 0 ? CoverNotice.bigShare * $0 : .infinity } ?? .infinity
        let compact = WayOutArt.pillSize(.compact, theme, .testing(shortcut: shortcut))
        func roomy(_ i: Int) -> Bool {
            WayOutArt.testingPillFrame(in: pieces[i].frame, placement: .centre, under: nil, size: compact, scale: scale) != nil
        }
        // Pieces with the way out are tried with their way-out line in place (the Testing line goes under it).
        func fits(_ i: Int) -> Bool {
            guard let place = pieces[i].wayOut else { return roomy(i) }
            let way = WayOutArt.layer(on: pieces[i].frame, placement: place, theme: theme, scale: scale)
            return WayOutArt.testingLayer(on: pieces[i].frame, placement: place, under: way, shortcut: shortcut, theme: theme, scale: scale) != nil
        }
        let wanted = pieces.indices.filter { pieces[$0].wayOut != nil || areas[$0] >= big }
        if let best = wanted.filter(fits).max(by: { areas[$0] < areas[$1] }) { return [best] }
        if areas.reduce(0, +) >= big, let largest = pieces.indices.filter(roomy).max(by: { areas[$0] < areas[$1] }) {
            return [largest]
        }
        return []
    }

    /// Replaces a root layer's covers with this plan's, in one transaction with no animation.
    public static func apply(_ plan: CoverPlan, to root: CALayer, theme: CoverTheme = .light, scale: CGFloat = 2,
                             notice: CoverNotice? = nil) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.sublayers = layers(for: plan, theme: theme, scale: scale, notice: notice)
        CATransaction.commit()
    }
}

enum LayerFactory {
    /// A plain cover is one opaque, flat, neutral fill: calm, and seamless where covers meet.
    static func layer(_ frame: CGRect, _ kind: CoverKind, _ theme: CoverTheme) -> CALayer {
        let l = CALayer()
        l.frame = frame
        l.isOpaque = true
        l.backgroundColor = theme.cover.cg()
        if case let .blur(tile) = kind, let img = image(tile) {
            l.contents = img
            l.contentsGravity = .resize
            l.magnificationFilter = .linear
            l.minificationFilter = .linear
        }
        return l
    }

    /// The blur tile as a tiny image, enlarged smoothly by the layer: soft colour only, no detail.
    static func image(_ t: BlurTile) -> CGImage? {
        guard t.columns > 0, t.rows > 0, t.rgba.count == t.columns * t.rows * 4,
              let provider = CGDataProvider(data: Data(t.rgba) as CFData) else { return nil }
        return CGImage(width: t.columns, height: t.rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: t.columns * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// The default form: one canvas per display.
@MainActor
public final class CoverCanvas: CoverPresenter {
    private var panels: [UInt32: CoverPanel] = [:]
    /// What each canvas holds now, so an update that draws exactly the same is not drawn again (each drawing is work for
    /// the window server, and the covers' own drawing must never be what keeps the screen busy).
    private var drawn: [UInt32: Drawn] = [:]
    private struct Drawn: Equatable { var plan: CoverPlan; var theme: CoverTheme; var notice: CoverNotice?; var menuBar: CGFloat; var scale: CGFloat; var frame: CGRect }
    /// When each canvas was last brought to the front of its level.
    private var frontedAt: [UInt32: TimeInterval] = [:]
    private let behind: BehindPrompt
    public var notice: CoverNotice?
    /// `windows` reads the window list (with the prompt's owner checks) just before a plan with a password prompt's
    /// hole is drawn; without it no hole ever opens.
    public init(notice: CoverNotice? = nil, windows: (@MainActor () -> WindowSnapshot?)? = nil) {
        self.notice = notice
        behind = BehindPrompt(windows: windows ?? { nil })
    }

    #if SAFESIGHTMAC_LAB
    public var onHolesDrawn: ((HolesDrawn) -> Void)? {
        get { behind.onDrew }
        set { behind.onDrew = newValue }
    }
    #endif

    static var primaryHeight: CGFloat { CGDisplayBounds(CGMainDisplayID()).height }

    /// Where a canvas now at `current` must go for a display at `display` (global display points), or nil to leave it.
    /// A display that comes back with new bounds (another resolution, another place) gets its canvas moved there. With no
    /// main display (every display asleep and gone from the lists) there is no height to place by: a canvas already up
    /// keeps its place, so it is where its display comes back. Only the frame changes: the level and click-through are
    /// set once, when the panel is made (`CoverPanel.make`).
    static func placement(of current: CGRect, display: CGRect, primaryHeight: CGFloat) -> CGRect? {
        guard primaryHeight > 0 else { return nil }
        let frame = CoverLayout.canvasFrame(display: display, primaryHeight: primaryHeight)
        return frame == current ? nil : frame
    }

    /// The screen showing a display, by its identifier.
    static func screen(_ id: UInt32) -> NSScreen? {
        NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
    }

    /// The last plans applied, for `keepUp`.
    private var applied: [CoverPlan] = []

    public func apply(_ plans: [CoverPlan]) {
        applied = plans
        behind.apply(plans, theme: CoverTheme.current, draw: { draw($0) }, again: { [weak self] in self?.apply($0) })
    }

    /// The same plans applied again: only what no longer matches is drawn (`Drawn`), as before the gate.
    public func keepUp() { apply(applied) }

    private func draw(_ plans: [CoverPlan]) {
        let ids = Set(plans.map(\.display.id))
        for (id, p) in panels where !ids.contains(id) { p.orderOut(nil); panels[id] = nil; drawn[id] = nil }
        let now = ProcessInfo.processInfo.systemUptime
        let theme = CoverTheme.current
        let primaryHeight = Self.primaryHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for plan in plans {
            let frame = CoverLayout.canvasFrame(display: plan.display.bounds, primaryHeight: primaryHeight)
            let panel = panels[plan.display.id] ?? CoverPanel.make(frame: frame)
            panels[plan.display.id] = panel
            if let moved = Self.placement(of: panel.frame, display: plan.display.bounds, primaryHeight: primaryHeight) {
                panel.setFrame(moved, display: false)
            }
            let root = panel.contentView!.layer!
            root.frame = CGRect(origin: .zero, size: frame.size)
            let screen = Self.screen(plan.display.id)
            let scale = screen?.backingScaleFactor ?? 2
            let menuBar = plan.wholeDisplay == nil ? 0 : MenuBarProbe.height(plan.display, screen: screen)
            let now_ = Drawn(plan: plan, theme: theme, notice: notice, menuBar: menuBar, scale: scale, frame: frame)
            let same = drawn[plan.display.id] == now_ && panel.isVisible
            if !same {
                root.sublayers = CoverDrawing.layers(for: plan, theme: theme, scale: scale, menuBar: menuBar, notice: notice)
                drawn[plan.display.id] = now_
            }
            // Ordered to the front of its level whenever its covers change, and at least four times a second while they
            // stay the same: a window that came up at the same level since never stays over the covers for long.
            if !same || now - (frontedAt[plan.display.id] ?? -.infinity) >= 0.25 {
                panel.orderFrontRegardless()
                frontedAt[plan.display.id] = now
            }
        }
        CATransaction.commit()
    }

    public func removeAll() {
        for p in panels.values { p.orderOut(nil) }
        panels = [:]
        drawn = [:]
        behind.removeAll()
    }
}

/// The pivot form: one overlay panel per cover.
@MainActor
public final class OverlayCovers: CoverPresenter {
    private var pool: [CoverPanel] = []
    public var notice: CoverNotice?
    /// When every panel was last brought to the front: at most four times a second, besides each panel newly shown.
    private var frontedAt: TimeInterval = -.infinity
    private let behind: BehindPrompt
    /// As for `CoverCanvas`: without `windows` no hole ever opens.
    public init(notice: CoverNotice? = nil, windows: (@MainActor () -> WindowSnapshot?)? = nil) {
        self.notice = notice
        behind = BehindPrompt(windows: windows ?? { nil })
    }

    #if SAFESIGHTMAC_LAB
    public var onHolesDrawn: ((HolesDrawn) -> Void)? {
        get { behind.onDrew }
        set { behind.onDrew = newValue }
    }
    #endif

    /// The last plans applied, for `keepUp`.
    private var applied: [CoverPlan] = []

    public func apply(_ plans: [CoverPlan]) {
        applied = plans
        behind.apply(plans, theme: CoverTheme.current, draw: { draw($0) }, again: { [weak self] in self?.apply($0) })
    }

    /// The same plans applied again, as before the gate.
    public func keepUp() { apply(applied) }

    private func draw(_ plans: [CoverPlan]) {
        let theme = CoverTheme.current
        let frames = plans.flatMap { plan in
            let screen = CoverCanvas.screen(plan.display.id)
            let menuBar = plan.wholeDisplay == nil ? 0 : MenuBarProbe.height(plan.display, screen: screen)
            let area = plan.display.bounds.width * plan.display.bounds.height
            let scale = screen?.backingScaleFactor ?? 2
            let pieces = CoverLayout.overlayPieces(plan, primaryHeight: CoverCanvas.primaryHeight, menuBar: menuBar)
            // Chosen across the display's pieces, then drawn piece by piece, each in its own window.
            let hosts = CoverDrawing.testingLineHosts(pieces, notice: notice, displayArea: area, theme: theme, scale: scale)
            return pieces.enumerated().map { ($0.element, scale, hosts.contains($0.offset)) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        while pool.count < frames.count { pool.append(CoverPanel.make(frame: CGRect(x: 0, y: 0, width: 1, height: 1))) }
        let now = ProcessInfo.processInfo.systemUptime
        let refront = now - frontedAt >= 0.25
        if refront { frontedAt = now }
        for (i, panel) in pool.enumerated() {
            guard i < frames.count else { panel.orderOut(nil); continue }
            var (piece, scale, lined) = frames[i]
            panel.setFrame(piece.frame, display: false)
            let root = panel.contentView!.layer!
            root.frame = CGRect(origin: .zero, size: piece.frame.size)
            piece.frame.origin = .zero
            root.sublayers = CoverDrawing.layers(for: [piece], theme: theme, scale: scale, notice: notice, testingLineOn: lined ? [0] : [])
            if refront || !panel.isVisible { panel.orderFrontRegardless() }
        }
        CATransaction.commit()
    }

    public func removeAll() {
        for p in pool { p.orderOut(nil) }
        behind.removeAll()
    }
}

/// The menu bar a whole-display cover leaves in sight: on the main display's mirror set only (`WayOut.leavesMenuBar`),
/// the screen's menu bar height, while the window list shows the menu bar on that display (`WayOut.menuBarHeight`).
/// Window titles are never read.
@MainActor
enum MenuBarProbe {
    static func height(_ display: DisplayDescriptor, screen: NSScreen?) -> CGFloat {
        // A mirror relationship counts only where the display shares its source's place (`MirrorSets.source`).
        let raw: (UInt32) -> UInt32? = { id in
            let m = CGDisplayMirrorsDisplay(id)
            return m == kCGNullDirectDisplay ? nil : m
        }
        guard WayOut.leavesMenuBar(display: display.id, main: CGMainDisplayID(), mirrorOf: { id in
            MirrorSets.source(of: id, mirrorOf: raw, bounds: { CGDisplayBounds($0) })
        }) else { return 0 }
        guard let screen else { return 0 }
        let inset = screen.frame.maxY - screen.visibleFrame.maxY
        guard inset > 0, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return 0 }
        let bars: [WindowInfo] = list.compactMap { d in
            guard let layer = d[kCGWindowLayer as String] as? Int, WayOut.menuBarLayers.contains(layer),
                  let b = d[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: b as CFDictionary)
            else { return nil }
            return WindowInfo(number: 0, ownerPID: 0, layer: layer, bounds: bounds)
        }
        return WayOut.menuBarHeight(display: display.bounds, topInset: inset, windows: bars)
    }
}

/// The presenter the coordinator draws with, watched for the Testing edition's stall watchdog and report: it is told
/// before every drawing whether a cover may be up (so a hang while drawing counts), and after it whether one is; it is
/// disarmed only once no cover is left. `onDrawn` hears every update drawn, and an empty list when every canvas is taken
/// off the screen (the lock screen, a pause), so the report never says a cover is up when none is.
@MainActor
public final class WatchedPresenter: CoverPresenter {
    private let inner: CoverPresenter
    private var showing = false
    public var onCoversShown: ((Bool) -> Void)?
    public var onDrawn: (([CoverPlan]) -> Void)?
    #if SAFESIGHTMAC_LAB
    /// Lab only: the password-prompt holes of the inner presenter's last drawing.
    public private(set) var lastHoles = HolesDrawn()
    /// Lab only: told when a drawing the inner presenter made outside `apply` (a hole opening on the next turn, a retry,
    /// the watch of a cut hole, `keepUp`) left the holes other than the last drawing did.
    public var onHolesRedrawn: ((HolesDrawn) -> Void)?
    private var applying = false
    #endif

    public init(_ inner: CoverPresenter) {
        self.inner = inner
        #if SAFESIGHTMAC_LAB
        inner.onHolesDrawn = { [weak self] h in
            guard let self else { return }
            let changed = h != self.lastHoles
            self.lastHoles = h
            if changed, !self.applying { self.onHolesRedrawn?(h) }
        }
        #endif
    }

    public var notice: CoverNotice? {
        get { inner.notice }
        set { inner.notice = newValue }
    }

    public func apply(_ plans: [CoverPlan]) {
        let now = plans.contains { $0.wholeDisplay != nil || !$0.items.isEmpty || !$0.promptHoles.isEmpty }
        if now || showing { onCoversShown?(true) }
        #if SAFESIGHTMAC_LAB
        applying = true
        #endif
        inner.apply(plans)
        #if SAFESIGHTMAC_LAB
        applying = false
        #endif
        showing = now
        onCoversShown?(now)
        onDrawn?(plans)
    }

    /// As `apply` with the same plans, for the watchdog; not an update drawn (`onDrawn` does not hear it).
    public func keepUp() {
        if showing { onCoversShown?(true) }
        inner.keepUp()
        onCoversShown?(showing)
    }

    public func removeAll() {
        inner.removeAll()
        showing = false
        onCoversShown?(false)
        onDrawn?([])
    }
}
