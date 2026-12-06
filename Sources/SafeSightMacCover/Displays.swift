// SPDX-License-Identifier: Apache-2.0
// Every display, one rule, on the main thread (register SD-111, SD-112; chapter 05, sections 5.13 and 5.14).
//
// - Every display the OS lists gets a canvas, covered whole from the moment it is listed, before any capture stream
//   exists for it, until a judged frame from a current stream lowers it (DisplayCoverage).
// - When macOS announces a display change (CoreGraphics' reconfiguration callback, begin flag), every display is
//   covered whole at once, on this thread, before the callback returns. Nothing waits for the judging queue.
// - After the change the displays are read again, a canvas is made for each new display at once, and capture
//   restarts once the change has been quiet for `settle`.
// - The OS's lists are read again at every drawing and on a short timer, so a change nobody announced is covered too.
import AppKit
import QuartzCore
import SafeSightMacWatcher

/// Reads the OS's display lists: AppKit's screens, CoreGraphics' active and online lists, each display's bounds and
/// the display it repeats in a mirror set.
@MainActor
public enum SystemDisplays {
    /// `capture`: ScreenCaptureKit's list, when known (it can only add a display). Nil when CoreGraphics' active list
    /// cannot be read: the caller then keeps every display covered and reads again shortly.
    public static func read(capture: [UInt32] = []) -> DisplayList? {
        guard let active = list(CGGetActiveDisplayList) else { return nil }
        let screens: [DisplayList.Screen] = NSScreen.screens.compactMap { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return DisplayList.Screen(id: n.uint32Value, frame: s.frame)
        }
        let main = CGMainDisplayID()
        return DisplayList.make(screens: screens, active: active, online: list(CGGetOnlineDisplayList) ?? [], capture: capture,
                                main: main, primaryHeight: CGDisplayBounds(main).height,
                                bounds: { CGDisplayBounds($0) },
                                mirrorOf: { let m = CGDisplayMirrorsDisplay($0); return m == kCGNullDirectDisplay ? nil : m })
    }

    static func list(_ get: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError) -> [UInt32]? {
        var count: UInt32 = 0
        guard get(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard get(count, &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }
}

/// What the coordinator reads to end a hold whose counterpart notification never came.
public struct SystemState: Equatable, Sendable {
    /// Some listed display is asleep.
    public var displaysAsleep: Bool
    /// This login session is the one on the console (not switched away).
    public var sessionOnConsole: Bool
    /// The screen is locked (the session dictionary's `CGSSessionScreenIsLocked`).
    public var screenLocked: Bool
    /// The lock screen (or login window) is drawn over every listed display: a window at or above the level the lock
    /// screen was seen at (`CoverLevel.lockScreenSeen`) covering each display whole. Read only while `away`.
    public var lockScreenUp: Bool
    public init(displaysAsleep: Bool, sessionOnConsole: Bool, screenLocked: Bool = false, lockScreenUp: Bool = false) {
        self.displaysAsleep = displaysAsleep; self.sessionOnConsole = sessionOnConsole; self.screenLocked = screenLocked
        self.lockScreenUp = lockScreenUp
    }

    /// The owner is at the lock screen or the login window, or another session has the console: covers must not be drawn.
    public var away: Bool { screenLocked || !sessionOnConsole }

    /// Reads CoreGraphics: `CGDisplayIsAsleep` for the listed displays, and the session's on-console flag.
    public static func read(displays: [UInt32]) -> SystemState {
        let asleep = displays.contains { CGDisplayIsAsleep($0) != 0 }
        let d = CGSessionCopyCurrentDictionary() as? [String: Any]
        let session = d?[kCGSessionOnConsoleKey as String] as? Bool
        let locked = d?["CGSSessionScreenIsLocked"] as? Bool
        var s = SystemState(displaysAsleep: asleep, sessionOnConsole: session ?? false, screenLocked: locked ?? false)
        if s.away { s.lockScreenUp = lockScreenCovers(displays.map { CGDisplayBounds($0) }) }
        return s
    }

    /// Seconds since the last keyboard, mouse or trackpad event in this session (CoreGraphics' combined session state;
    /// no event's content is read). Nil when it cannot be read.
    public static func secondsSinceInput() -> TimeInterval? {
        guard let any = CGEventType(rawValue: ~0) else { return nil }
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        return s.isFinite && s >= 0 ? s : nil
    }

    /// Whether every display is covered whole by a window at or above the lock screen's level (the window list gives levels
    /// and frames only; no name is read). False with no display, or when the list cannot be read.
    public static func lockScreenCovers(_ displays: [CGRect]) -> Bool {
        guard !displays.isEmpty, let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        let shields: [CGRect] = list.compactMap { d in
            guard let layer = d[kCGWindowLayer as String] as? Int, layer >= CoverLevel.lockScreenSeen,
                  (d[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.001,
                  let b = d[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            return r
        }
        return lockScreenCovers(displays, shields: shields)
    }

    /// The pure rule: every display lies inside one of `shields` (to within a point).
    public static func lockScreenCovers(_ displays: [CGRect], shields: [CGRect]) -> Bool {
        !displays.isEmpty && displays.allSatisfy { d in shields.contains { $0.insetBy(dx: -1, dy: -1).contains(d) } }
    }
}

/// CoreGraphics' display reconfiguration callback (CGDisplayRegisterReconfigurationCallback): called before a change
/// is applied (`willChange`, the begin flag) and once for each display after it (`didChange`).
public final class DisplayReconfiguration {
    public let handler: (DisplayChange, UInt32) -> Void
    /// Called before the handler when macOS says a display was removed (`kCGDisplayRemoveFlag`): it is gone, not asleep.
    /// Display sleep sends no such call (it sent no call at all in the virtual Mac, run 18).
    public var removed: ((UInt32) -> Void)?
    /// Called before the handler when macOS says a display was added (`kCGDisplayAddFlag`).
    public var added: ((UInt32) -> Void)?
    public private(set) var registered = false

    public init(_ handler: @escaping (DisplayChange, UInt32) -> Void) { self.handler = handler }

    /// Registers the callback. Register it on the main thread: macOS calls it back on the thread that registered it,
    /// through that thread's run loop.
    public func start() {
        guard !registered else { return }
        registered = CGDisplayRegisterReconfigurationCallback(Self.callback, Unmanaged.passUnretained(self).toOpaque()) == .success
    }

    public func stop() {
        guard registered else { return }
        CGDisplayRemoveReconfigurationCallback(Self.callback, Unmanaged.passUnretained(self).toOpaque())
        registered = false
    }

    /// The C callback. On the main thread the handler runs at once, so the covers are drawn before the callback
    /// returns; from any other thread it is sent to the main thread.
    public static let callback: CGDisplayReconfigurationCallBack = { id, flags, info in
        guard let info else { return }
        let me = Unmanaged<DisplayReconfiguration>.fromOpaque(info).takeUnretainedValue()
        let change = DisplayChange(flags: flags)
        let after = !flags.contains(.beginConfigurationFlag)
        let gone = after && flags.contains(.removeFlag), new = after && flags.contains(.addFlag)
        let run = { if gone { me.removed?(id) }; if new { me.added?(id) }; me.handler(change, id) }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }
}

/// Decides, on the main thread, what every display shows, and draws it. It owns the display rule (DisplayCoverage),
/// the presenter and the timing of capture restarts. The app wires it to the capture layer and the judging queue.
@MainActor
public final class CoverCoordinator {
    public let coverage: DisplayCoverage
    public private(set) var running = false
    /// What was drawn last: one plan per display the OS lists, then one for each display kept after it left
    /// (`departedKeep`).
    public private(set) var shown: [CoverPlan] = []
    /// What was drawn last for the displays the OS lists, without the kept ones: what the repair card and the status
    /// go by, so a display that left never puts the card or a fault on the display the owner is working on.
    public private(set) var listedShown: [CoverPlan] = []
    /// Restarts every capture stream (after a change has settled, or when the detector is ready). The generation is
    /// taken here, on the main thread, when the restart is asked for: a display change after this outranks it, however
    /// late the streams start.
    public var restartCapture: (@MainActor (_ generation: Int) -> Void)?
    /// Starts streams only for displays without one: a display ScreenCaptureKit did not list yet, a stream that stopped.
    public var topUpCapture: (@MainActor (_ generation: Int) -> Void)?
    /// Stops every capture stream and starts none (asleep, locked, or another session on the console). Capture starts
    /// again with the restart that follows the end of the hold; every display stays covered whole until a judged frame
    /// of a stream started after that.
    public var pauseCapture: (@MainActor (_ generation: Int) -> Void)?
    /// Hands the judging queue the judged displays (counted here from the OS's lists) and each display's required
    /// stream generation. Called whenever either changes.
    public var judging: (@MainActor (_ judged: [UInt32], _ required: [UInt32: Int]) -> Void)?
    /// After every drawing.
    public var onShown: (@MainActor ([CoverPlan]) -> Void)?
    /// Asks the app to call `tick` after this many seconds: a restart or a retry is due.
    public var wake: (@MainActor (TimeInterval) -> Void)?

    /// How long a change must be quiet before capture restarts.
    public nonisolated static let settle: TimeInterval = 0.2
    /// An announced change with no call after it is treated as finished after this long.
    public nonisolated static let unfinishedChange: TimeInterval = 3
    /// Retries for a display with no stream (ScreenCaptureKit's list can lag a new display): after 1, 2 and 4 s, then
    /// not until the next change. The display stays covered whole meanwhile.
    public nonisolated static let topUpDelays: [TimeInterval] = [1, 2, 4]
    /// A sleep, display-sleep or session hold whose wake or return notification never came ends once the OS says it
    /// is over and the hold has lasted this long (awake time): displays awake, the session on the console.
    public nonisolated static let holdCheckAfter: [HoldReason: TimeInterval] = [.displaysAsleep: 2, .session: 2, .sleep: 10, .locked: 0,
                                                                                .screenSaver: 1]
    /// A screen saver hold whose stop notification never came ends once the owner is seen using the Mac (any keyboard,
    /// mouse or trackpad event, which ends a screen saver) later than this long after the hold began. Input in the first
    /// moments (the mouse still moving into a hot corner) does not count.
    public nonisolated static let screenSaverInputGrace: TimeInterval = 1
    /// While the screen locks, every display stays covered whole (below the lock screen's level) until the lock screen is
    /// seen drawn over it; then the canvases are taken off. If it is not seen within this long, they are taken off anyway:
    /// a cover must never be what stands in front of the password field.
    public nonisolated static let lockScreenWait: TimeInterval = 10
    /// While the screen is locked, the canvases stay below the lock screen, covered whole, for as long as it is seen over
    /// every listed display, so the screen is covered the moment the lock screen goes. If it stops being seen while the
    /// screen is still locked, they are taken off after this long: as long as the wait for it at the lock, so a lock flag
    /// that lags the unlock keeps the cover until the unlock is read and the displays are judged again. They stay below
    /// the lock screen's level and click-through throughout, so a lock screen that is drawn is always in front of them.
    public nonisolated static let lockScreenGone: TimeInterval = lockScreenWait
    /// While the lock screen is seen, it is looked for again this often (it is read from the window list).
    public nonisolated static let lockScreenRecheck: TimeInterval = 1
    /// A display that leaves the OS's lists keeps its canvas, covered whole, while any hold is on (sleep, display sleep,
    /// the lock, a change) and for this long after the last one ends and after it left: a display that sleeps can drop
    /// out of the lists and come back at wake (a monitor can take many seconds), and a canvas made only once it is back
    /// left it bare for a moment. A display still gone then is gone for good, and its canvas is taken off. It is let go
    /// at once when macOS says it was removed (`displayRemoved`), when it now mirrors another, or when its old place
    /// overlaps a listed display (that display's own canvas covers that place now).
    public nonisolated static let departedKeep: TimeInterval = 30

    private let presenter: CoverPresenter
    private let read: @MainActor ([UInt32]) -> DisplayList?
    private let flush: @MainActor () -> Void
    private let clock: @MainActor () -> TimeInterval
    private let state: @MainActor ([UInt32]) -> SystemState
    private let secondsSinceInput: @MainActor () -> TimeInterval?
    private var holdSince: [HoldReason: TimeInterval] = [:]
    private var seenByCapture: [UInt32] = []
    public private(set) var restartDue: TimeInterval?
    public private(set) var topUpDue: TimeInterval?
    private var topUps = 0
    private var stalled: Set<UInt32> = []
    private var unjudged: [UInt32: [CGRect]] = [:]
    private var handedToJudging: (judged: [UInt32], required: [UInt32: Int])?
    /// Displays that left the OS's lists and still have their canvas, covered whole (`departedKeep`), and when each left.
    private var departed: [UInt32: (display: DisplayDescriptor, since: TimeInterval)] = [:]
    /// The displays listed at the last drawing, to see which left.
    private var lastListed: [DisplayDescriptor] = []
    /// When the last hold ended (the clock's value), for `departedKeep`.
    private var holdEndedAt: TimeInterval = -.infinity
    /// While locked: whether the lock screen has been seen over every listed display, since when it has not been seen
    /// after that, and when to look for it again.
    private var lockScreenSeen = false
    private var lockScreenMissingSince: TimeInterval?
    private var lockScreenCheckDue: TimeInterval?
    /// While locked, no display was listed at the last look (all asleep and out of the lists): when one is listed again,
    /// the wait for the lock screen starts again (`lockScreenWait`).
    private var lockedWithNoDisplay = false
    /// While locked: the lock screen has been seen since the wait for it last started. Only then may the wait start
    /// again (a display joining, or one listed again after none was): a display that keeps leaving and coming back
    /// cannot put off for ever the end of the wait for a lock screen never seen.
    private var lockWaitEarned = false
    /// A listed display has been read awake since this time, while a sleep or display-sleep hold waits to end: after
    /// `departedKeep` of it, a kept display still reading asleep no longer holds the sleep on.
    private var listedAwakeSince: TimeInterval?
    /// Displays macOS said were removed (`displayRemoved`), until macOS says one was added again or CoreGraphics' active
    /// list shows it again: never kept.
    private var removedBySystem: Set<UInt32> = []
    /// While locked: the displays listed at the last look, to see one join (its lock screen is waited for afresh).
    private var lockListed: Set<UInt32>?
    /// While locked: what was last handed to the presenter (`[]`: every canvas taken off), so the same is not drawn
    /// again at every look. Nil: unknown, drawn at the next look.
    private var lockDrawn: [CoverPlan]?
    private let activeIDs: @MainActor () -> [UInt32]?

    public init(presenter: CoverPresenter, generations: GenerationCounter,
                read: @escaping @MainActor ([UInt32]) -> DisplayList? = { SystemDisplays.read(capture: $0) },
                flush: @escaping @MainActor () -> Void = { CATransaction.flush() },
                clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                state: @escaping @MainActor ([UInt32]) -> SystemState = { SystemState.read(displays: $0) },
                secondsSinceInput: @escaping @MainActor () -> TimeInterval? = { SystemState.secondsSinceInput() },
                activeIDs: (@MainActor () -> [UInt32]?)? = nil) {
        self.coverage = DisplayCoverage(generations: generations)
        self.presenter = presenter; self.read = read; self.flush = flush; self.clock = clock; self.state = state
        self.secondsSinceInput = secondsSinceInput
        // CoreGraphics' active list (not AppKit's or ScreenCaptureKit's): what says a removed display is back.
        self.activeIDs = activeIDs ?? { SystemDisplays.list(CGGetActiveDisplayList) }
    }

    // MARK: Life

    /// Every display the OS lists gets a canvas, covered whole, before any stream exists. Capture starts when the app
    /// calls `restartNow` (once the detector is ready).
    public func start() {
        running = true
        coverage.detectorFailed = false
        coverage.reset(read(seenByCapture) ?? coverage.list)
        holdSince = [:]
        resetRetries(); restartDue = nil
        handedToJudging = nil
        departed = [:]; lastListed = []; removedBySystem = []
        resetLockWatch(); lockDrawn = nil
        present(urgent: true)
    }

    /// Removes every cover (Pause in the practice state, Quit).
    public func stop() {
        running = false
        restartDue = nil; topUpDue = nil
        presenter.removeAll()
        gate.reset()
        shown = []; listedShown = []
        departed = [:]; lastListed = []; removedBySystem = []
        resetLockWatch(); lockDrawn = nil
        onShown?(shown)
    }

    /// Try again: every display is covered whole again until judged. Capture restarts when the app calls `restartNow`.
    public func restart() {
        guard running else { start(); return }
        coverage.detectorFailed = false
        if !coverage.holds.isEmpty { holdEndedAt = clock() }
        coverage.reset(read(seenByCapture) ?? coverage.list)
        holdSince = [:]
        resetLockWatch()
        resetRetries(); restartDue = nil
        present(urgent: true)
    }

    /// A copy of the Testing edition that took over from a stuck copy: every display stays covered whole, whatever is
    /// judged, until that copy has ended (`otherCopyGone`), and then until a frame captured by a stream started after
    /// that moment is judged.
    public var waitingForOtherCopy: Bool { coverage.waitingForOtherCopy }
    public func waitForOtherCopy() {
        coverage.waitForOtherCopy()
        present(urgent: true)
    }

    /// The stuck copy has ended: capture starts again (now, or once a hold is over), and only its frames can lower a
    /// cover. Returns the lowest generation they will have.
    @discardableResult
    public func otherCopyGone() -> Int {
        guard coverage.waitingForOtherCopy else { return coverage.generations.current + 1 }
        let from = coverage.otherCopyGone()
        restartNow()
        present(urgent: true)
        return from
    }

    /// Restarts capture now (the detector has just become ready), or as soon as a change in progress is done.
    public func restartNow() {
        guard running else { return }
        guard coverage.hold == nil else { restartDue = clock(); return }
        restartDue = nil
        restartCapture?(coverage.newRequest())
    }

    /// The detector could not load: every display is covered whole, including any display attached later.
    public func detectorFailed() {
        guard running else { return }
        coverage.detectorFailed = true
        present(urgent: true)
    }

    /// A warm-up that ran past `WARM_UP_LIMIT` has ended well: the detector failure it caused is over. Unlike `restart`,
    /// every hold (asleep, locked, another session, a display change) stays: the displays stay covered whole, and capture
    /// restarts only through `restartNow`, which waits for the holds to end.
    public func detectorRecovered() {
        guard running else { return }
        coverage.detectorFailed = false
        present(urgent: true)
    }

    // MARK: Display changes

    /// macOS announced a change (`.change`), or the Mac or its displays are going to sleep, or the session is going
    /// away: every display is covered whole now, and stays covered until `didChange` with the same reason. An
    /// announced change that never finishes is treated as finished after `unfinishedChange`.
    public func willChange(_ reason: HoldReason = .change) {
        guard running else { return }
        let ends = reason == .change ? clock() + Self.unfinishedChange : nil
        if holdSince[reason] == nil { holdSince[reason] = clock() }
        if reason == .sleep || reason == .displaysAsleep { listedAwakeSince = nil }
        coverage.hold(reason, until: ends)
        if ends != nil { wake?(Self.unfinishedChange) }
        if reason != .change, !coverage.holds.contains(.locked), state(coverage.list.ids).away {
            holdSince[.locked] = clock()
            resetLockWatch()
            coverage.hold(.locked)
        }
        present(urgent: true)
        if reason != .change { pauseForHold() }
    }

    /// A change has been applied (`.change`), or the Mac or its displays woke, or the session came back, or the screen
    /// saver stopped. The displays are read again and every display, a new one included, is covered whole until a judged
    /// frame from a stream started after the change has settled.
    ///
    /// The end of any other hold (a wake, the unlock, the session back) also ends a screen saver hold: the owner is back,
    /// so the screen saver is over even if its stop notification never came. Ending a hold never lowers a cover.
    public func didChange(_ reason: HoldReason = .change) {
        guard running else { return }
        // A screen saver stop with no screen saver hold on is not a change: nothing was paused, so nothing restarts.
        if reason == .screenSaver, !coverage.holds.contains(.screenSaver) { return }
        let saverEnds = coverage.holds.contains(.screenSaver) && reason != .change
        holdSince[reason] = nil
        if reason != .change, reason != .screenSaver, coverage.holds.contains(.screenSaver) {
            holdSince[.screenSaver] = nil
            coverage.release(.screenSaver, coverage.list)
        }
        // The screen saver ends while the screen is locked: the lock screen is drawn only now, so the wait for it starts
        // now. The canvases stay, covered whole and below its level, until it is seen or `lockScreenWait` has passed.
        if saverEnds, coverage.holds.contains(.locked) { holdSince[.locked] = clock(); resetLockWatch() }
        if reason == .locked { resetLockWatch() }
        // The Mac or its displays wake while the screen is locked: the lock screen is drawn again only now, so the wait
        // for it starts now, and nothing seen or missed before the sleep counts (a lock screen missed just before the
        // sleep would otherwise take every canvas off at the wake).
        if reason == .sleep || reason == .displaysAsleep, coverage.holds.contains(reason), coverage.holds.contains(.locked) {
            holdSince[.locked] = clock(); resetLockWatch()
        }
        // Every hold ending counts for `departedKeep`: a display that dropped out while the Mac slept keeps its canvas a
        // while after the wake, until it is back or gone for good.
        if coverage.holds.contains(reason) || saverEnds { holdEndedAt = clock() }
        if let new = read(seenByCapture) {
            coverage.release(reason, new)
        } else {
            coverage.release(reason, coverage.list)
            coverage.hold(.change, until: clock() + 1)
        }
        resetRetries()
        draw(urgent: true)
        requestRestart(after: Self.settle)
        // A wake or the session's return can come with the lock already over: end that hold now, not at the next tick,
        // so the displays are drawn covered whole at once rather than left bare for up to a tick.
        if reason != .change { checkSystem() }
    }

    /// macOS said this display was removed (the reconfiguration callback's remove flag, which display sleep does not
    /// send): it is not kept after it leaves the lists (`departedKeep`), and is let go now if it already was. Not while
    /// the Mac or its displays are asleep: a display that leaves then is kept as asleep (a wrong-display cover cannot
    /// come of it: a kept canvas is let go once a listed display stands where it was).
    public func displayRemoved(_ id: UInt32) {
        guard !coverage.holds.contains(.sleep), !coverage.holds.contains(.displaysAsleep) else { return }
        removedBySystem.insert(id)
        guard departed.removeValue(forKey: id) != nil, running else { return }
        draw(urgent: true)
    }

    /// macOS said this display was added (the reconfiguration callback's add flag): if it had been removed, it is kept
    /// like any other display the next time it leaves.
    public func displayAdded(_ id: UInt32) { removedBySystem.remove(id) }

    /// macOS said the screen was locked or unlocked. Like any notification, any app could post it, so it only asks for
    /// the OS's own state to be read now rather than at the next tick: a lock seen starts the `.locked` hold, an unlock
    /// seen ends it, and the displays come back covered whole at once. A false notice changes nothing.
    public func lockMayHaveChanged() {
        guard running else { return }
        checkSystem()
    }

    // MARK: From the judging queue and the capture layer

    /// A plan made from a frame of stream `generation`. Drawn only if the display rule accepts it.
    public func deliver(_ plan: CoverPlan, generation: Int) {
        guard running, coverage.accept(plan, generation: generation) else { return }
        present()
    }

    /// A display has no stream for request or stream `generation` (none could start, or it stopped by itself). It is
    /// covered whole, and retried a few times.
    public func fault(_ id: UInt32, _ cause: FaultCause, generation: Int) {
        guard running else { return }
        coverage.fault(id, cause, generation: generation)
        if [.noStream, .streamStopped, .noPermissionOrNoContent].contains(cause), coverage.list.descriptor(id) != nil {
            scheduleTopUp()
        }
        present()
    }

    /// A stream of this generation was stopped on purpose: its frames never count again, and a plan from it no longer
    /// shows.
    public func retire(_ id: UInt32, generation: Int) {
        guard running else { return }
        coverage.retire(id, generation: generation)
        present()
    }

    /// The displays ScreenCaptureKit listed. It can add a display; it never takes one away.
    public func captureSaw(_ ids: [UInt32]) {
        guard running else { return }
        seenByCapture = ids
        if let new = read(ids), coverage.add(new) {
            resetRetries()
            requestRestart(after: Self.settle)
        }
        draw(urgent: false)
    }

    // MARK: Time

    /// Runs what is due (a restart after a change has settled, a retry, the end of an announced change that never
    /// finished) and reads the OS's lists again. `stalled`: displays whose judging has fallen too far behind.
    /// `unjudged`: changed areas left waiting too long to be judged, covered until they are.
    public func tick(stalled: Set<UInt32> = [], unjudged: [UInt32: [CGRect]] = [:]) {
        guard running else { return }
        let now = clock()
        holdIfAway(now)
        var redraw = stalled != self.stalled || unjudged != self.unjudged
        self.stalled = stalled
        self.unjudged = unjudged
        if let e = coverage.holdEnds, now >= e { didChange(); redraw = false }
        endHoldsThatAreOver(now)
        if coverage.hold == nil, let r = restartDue, now >= r {
            restartDue = nil; topUpDue = nil
            restartCapture?(coverage.newRequest())
        }
        if coverage.hold == nil, let t = topUpDue, now >= t {
            topUpDue = nil
            topUpCapture?(coverage.newRequest())
        }
        if refresh() { redraw = true }
        if lockWatchDue(now) { redraw = true }
        if departedDue(now) { redraw = true }
        if redraw { draw(urgent: true) }
    }

    /// Reads the OS's own state now: starts the `.locked` hold if the owner is away, and ends any hold that is over.
    private func checkSystem() {
        let now = clock()
        holdIfAway(now)
        endHoldsThatAreOver(now)
    }

    /// Read from the OS itself (never from a notification any app could post): at the lock screen, or with another
    /// session on the console, no cover is drawn (`.locked`); it ends once the OS says the owner is back.
    private func holdIfAway(_ now: TimeInterval) {
        guard !coverage.holds.contains(.locked), state(coverage.list.ids).away else { return }
        holdSince[.locked] = now
        resetLockWatch()
        coverage.hold(.locked)
        draw(urgent: true)
        pauseForHold()
    }

    // MARK: Drawing

    /// Reads the OS's lists, then draws one plan per listed display. A display that appeared since is covered whole at
    /// once; a change nobody announced also restarts capture.
    public func present(urgent: Bool = false) {
        guard running else { return }
        refresh()
        draw(urgent: urgent)
    }

    /// Returns true when the OS's lists changed (or could not be read).
    @discardableResult
    private func refresh() -> Bool {
        guard let new = read(seenByCapture) else {
            // The lists could not be read: everything stays covered, and they are read again shortly.
            if coverage.hold == nil { coverage.hold(.change, until: clock() + 1); wake?(1) }
            return true
        }
        guard coverage.update(new) else { return false }
        resetRetries()
        requestRestart(after: Self.settle)
        return true
    }

    /// The last update handed to the presenter, so one exactly like it is not handed over again.
    private var gate = DrawGate()
    /// The presenter was cleared by someone else (the emergency quit): the next update is drawn whatever it holds.
    public func presenterCleared() { gate.reset(); lockDrawn = nil }

    /// True while the canvases are drawn covered whole during a lock, waiting for the lock screen to be drawn.
    public private(set) var waitingForLockScreen = false

    private func draw(urgent: Bool) {
        guard running else { return }
        listedShown = coverage.shown(stalled: stalled, unjudged: unjudged)
        shown = listedShown + keepDeparted(clock())
        // At the lock screen no cover may stand in front of the password field. The canvases sit below the lock screen's
        // level (`CoverLevel.canvas` is under `CoverLevel.lockScreenSeen`), so while the lock screen is seen drawn over
        // every listed display they stay, covered whole, under it: the screen is covered the moment the lock screen goes
        // (taking them off at the lock left the screen bare at the wake until they were drawn again). The lock screen
        // takes a moment (seconds, on a slow Mac) to be drawn after the session says it is locked; until it is seen they
        // stay too, for `lockScreenWait` at most. If it is never seen in that time, or it stops being seen for
        // `lockScreenGone` while the screen is still locked, every canvas is taken off. With no display listed at all
        // (every display asleep and dropped from the lists) nothing is in sight, and they stay, unless the lock screen was
        // never seen and that wait is over. The wait starts again only after the lock screen was seen (a display joining,
        // one listed again) and at the end of a sleep or display-sleep hold. Everything counts as
        // covered whole meanwhile, and is drawn covered whole on the way back.
        //
        // While the screen saver runs, the canvases stay up, covered whole, locked or not: with a password asked at once
        // the session counts as locked while the screen saver is still what is in sight, and the lock screen is not drawn
        // until it ends. They stay below the lock screen's level as always. The lock screen rule applies once the screen
        // saver hold ends (its stop, another hold's end, or input seen); the wait for the lock screen starts again then.
        if coverage.holds.contains(.locked), !coverage.holds.contains(.screenSaver) {
            // Drawn here some other way: the next update after the lock is drawn whatever it holds.
            gate.reset()
            let now = clock()
            let (stay, seen) = canvasesStayWhileLocked(now)
            waitingForLockScreen = stay && !seen
            // The same drawing is not handed over again at every look: only when it changes.
            let wanted = stay ? shown : []
            if lockDrawn != wanted {
                if stay { presenter.apply(shown) } else { presenter.removeAll() }
                lockDrawn = wanted
            }
            // While the Mac or its displays sleep, nothing is in sight and nothing is looked for; the wake draws again.
            if coverage.holds.contains(.sleep) || coverage.holds.contains(.displaysAsleep) {
                lockScreenCheckDue = nil
            } else {
                // Looked for often while waiting for it; once a second once seen, with no display listed, or with the
                // canvases off (if the lock screen comes back, they go back under it).
                let again = !stay || seen || lockedWithNoDisplay ? Self.lockScreenRecheck : 0.1
                lockScreenCheckDue = now + again
                wake?(again)
            }
        } else {
            waitingForLockScreen = false
            lockScreenCheckDue = nil
            lockDrawn = nil
            // An update exactly like the last one drawn is not drawn again (`DrawGate`): the judging hands one over for
            // every frame the capture sends, most of them the same.
            // What is on screen is still checked against it at every update (`keepUp`), as before.
            if gate.shouldDraw(shown, now: clock(), urgent: urgent) { presenter.apply(shown) } else { presenter.keepUp() }
        }
        if urgent { flush() }
        let judged = coverage.list.judged, required = coverage.required
        if handedToJudging.map({ $0.judged != judged || $0.required != required }) ?? true {
            handedToJudging = (judged, required)
            judging?(judged, required)
        }
        onShown?(shown)
    }

    /// Sleep, display sleep, the screen saver, the lock screen or another session: nothing on screen is this session's to
    /// judge, so capture stops (it costs energy and judges nothing that could be shown). It never lowers a cover: every
    /// display is covered whole by the hold already, and the streams' stops retire their generations. Any restart already
    /// due waits for the end of the hold, which restarts capture; the coming restart outranks this pause.
    private func pauseForHold() {
        guard coverage.holds.contains(where: { $0 != .change }) else { return }
        topUpDue = nil
        pauseCapture?(coverage.newRequest())
    }

    private func requestRestart(after delay: TimeInterval) {
        restartDue = clock() + delay
        wake?(delay)
    }

    private func scheduleTopUp() {
        guard topUpDue == nil, restartDue == nil, topUps < Self.topUpDelays.count else { return }
        let d = Self.topUpDelays[topUps]
        topUps += 1
        topUpDue = clock() + d
        wake?(d)
    }

    private func resetRetries() { topUps = 0; topUpDue = nil }

    // MARK: The lock screen and displays that left

    private func resetLockWatch(keepEarned: Bool = false) {
        lockScreenSeen = false; lockScreenMissingSince = nil; lockScreenCheckDue = nil; lockedWithNoDisplay = false
        lockListed = nil
        if !keepEarned { lockWaitEarned = false }
    }

    /// During the lock (the screen saver not running): whether the canvases stay, and whether the lock screen is seen.
    /// With no display listed (every display asleep and out of the lists) nothing is in sight: they stay, unless the
    /// lock screen was never seen and the wait for it is over, and nothing counts as seen. When a display is listed again, the lock screen is waited for afresh, `lockScreenWait` at most:
    /// after a wake it may take as long to be drawn as at the lock. The wait starts afresh only if the lock screen was
    /// seen since it last started (`lockWaitEarned`); otherwise the wait already running goes on, so it always ends.
    private func canvasesStayWhileLocked(_ now: TimeInterval) -> (stay: Bool, seen: Bool) {
        if coverage.list.displays.isEmpty {
            if !lockedWithNoDisplay { resetLockWatch(keepEarned: true); lockedWithNoDisplay = true }
            // They stay if the lock screen was seen since the wait started, or that wait is not over: a lock screen never
            // seen in time does not get its canvases back by every display leaving.
            return (lockWaitEarned || now - (holdSince[.locked] ?? now) < Self.lockScreenWait, false)
        }
        if lockedWithNoDisplay {
            let earned = lockWaitEarned
            resetLockWatch()
            if earned { holdSince[.locked] = now }
        }
        // A display that joins during the lock (plugged in, or back from sleep): the lock screen takes a moment to reach
        // it, so it is waited for afresh, as at the lock, if it was seen since the wait last started.
        let ids = Set(coverage.list.ids)
        if let before = lockListed, !ids.isSubset(of: before), lockWaitEarned {
            lockScreenSeen = false; lockScreenMissingSince = nil; lockWaitEarned = false
            holdSince[.locked] = now
        }
        lockListed = ids
        if state(coverage.list.ids).lockScreenUp {
            lockScreenSeen = true
            lockWaitEarned = true
            lockScreenMissingSince = nil
            return (true, true)
        }
        if lockScreenSeen {
            let missing = lockScreenMissingSince ?? now
            lockScreenMissingSince = missing
            return (now - missing < Self.lockScreenGone, false)
        }
        return (now - (holdSince[.locked] ?? now) < Self.lockScreenWait, false)
    }

    /// At a tick during the lock: the lock screen is due to be looked for again (every 0.1 s while waiting for it, once a
    /// `lockScreenRecheck` otherwise).
    private func lockWatchDue(_ now: TimeInterval) -> Bool {
        guard coverage.holds.contains(.locked), !coverage.holds.contains(.screenSaver), running,
              !coverage.holds.contains(.sleep), !coverage.holds.contains(.displaysAsleep) else { return false }
        guard let due = lockScreenCheckDue else { return true }
        return now >= due
    }

    /// The plans for displays that left the OS's lists and keep their canvas, covered whole (`departedKeep`). A display
    /// back in the lists, or now repeating another (a mirror: no canvas of its own), is no longer kept; one still gone
    /// `departedKeep` after it left and after the last hold ended, with no hold on, is gone for good.
    private func keepDeparted(_ now: TimeInterval) -> [CoverPlan] {
        let list = coverage.list
        if !removedBySystem.isEmpty, let active = activeIDs() { removedBySystem.subtract(active) }
        for d in lastListed where list.descriptor(d.id) == nil && departed[d.id] == nil && !removedBySystem.contains(d.id) {
            departed[d.id] = (d, now)
        }
        lastListed = list.displays
        for (id, kept) in departed where list.descriptor(id) != nil || list.mirrors[id] != nil
            || list.displays.contains(where: { $0.bounds.intersects(kept.display.bounds) }) {
            departed[id] = nil
        }
        if coverage.holds.isEmpty {
            departed = departed.filter { now - max($0.value.since, holdEndedAt) < Self.departedKeep }
        }
        return departed.values.sorted { $0.display.id < $1.display.id }.map { .covered($0.display, because: .displayChanging) }
    }

    /// At a tick: a display kept after it left is due to be let go.
    private func departedDue(_ now: TimeInterval) -> Bool {
        guard !departed.isEmpty, coverage.holds.isEmpty else { return false }
        return departed.values.contains { now - max($0.since, holdEndedAt) >= Self.departedKeep }
    }

    /// A sleep, display-sleep or session hold ends without its notification once the OS says it is over: the listed
    /// displays are awake (and, for sleep, the session is on the console), or the session is back on the console. A
    /// screen saver hold ends once the owner is seen using the Mac after it began (keyboard, mouse or trackpad: any of
    /// them ends a screen saver); while that cannot be read, it waits for its notification or another hold's end. It
    /// is ended as its notification would end it: every display stays covered until judged by restarted streams.
    private func endHoldsThatAreOver(_ now: TimeInterval) {
        let waiting = coverage.holds.filter { $0 != .change }
        guard !waiting.isEmpty else { return }
        // The displays kept after they left count too: a display asleep can drop out of the lists (every display, in the
        // virtual Mac), and read from the listed ones only it would look awake. Not for ever: once a listed display has
        // been awake for `departedKeep`, a kept display still reading asleep no longer holds the sleep on (a lost wake
        // notification would otherwise hold the display in use covered whole with no end).
        let listed = coverage.list.ids
        var s = state(listed)
        if !listed.isEmpty, !s.displaysAsleep { listedAwakeSince = listedAwakeSince ?? now } else { listedAwakeSince = nil }
        let kept = departed.keys.filter { !listed.contains($0) }.sorted()
        if !kept.isEmpty, now - (listedAwakeSince ?? now) < Self.departedKeep, state(kept).displaysAsleep {
            s.displaysAsleep = true
        }
        // With no display listed at all, a sleep is never taken as over: the wake notification, or a display back, ends it.
        let noneListed = coverage.list.displays.isEmpty
        for reason in waiting.sorted(by: { "\($0)" < "\($1)" }) {
            // An earlier reason's end can end this one too (the screen saver ends with any other hold).
            guard coverage.holds.contains(reason), let since = holdSince[reason], let after = Self.holdCheckAfter[reason],
                  now - since >= after else { continue }
            let over: Bool
            switch reason {
            case .displaysAsleep: over = !s.displaysAsleep && !noneListed
            case .session: over = s.sessionOnConsole
            case .sleep: over = !s.displaysAsleep && s.sessionOnConsole && !noneListed
            case .locked: over = !s.away
            case .screenSaver: over = secondsSinceInput().map { $0 < now - since - Self.screenSaverInputGrace } ?? false
            case .change: over = false
            }
            if over { didChange(reason) }
        }
    }
}
