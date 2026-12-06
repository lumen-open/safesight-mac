// SPDX-License-Identifier: Apache-2.0
// The new copy's side of the handover after a stall (Handover), from the moment the stuck copy answered its claim until
// it says it is ready. Main thread. The app hands it what it needs (the displays macOS lists, whether the window
// server shows this copy's canvases, a way to run something later); nothing here draws or reads the screen itself.
import Foundation

extension Handover {
    public final class NewCopy {
        /// The window list is read every `readyPoll` seconds, at most `readyTries` times a round; `readyAfter` more
        /// seconds pass between the canvases being seen and `ready` (a few frames, for them to reach the glass).
        public static let readyPoll: TimeInterval = 0.02
        public static let readyTries = 50
        public static let readyAfter: TimeInterval = 0.05
        /// Whether the owner quit during the stall is looked at every `quitPoll` seconds, for `watchFor` seconds at most
        /// (the stuck copy has ended by then, whatever happened: `StallExit.hardCap`).
        public static let quitPoll: TimeInterval = 0.1
        public static let watchFor: TimeInterval = 15
        /// After `ready`, ⌃⌥⌘Q is asked for every `shortcutPoll` seconds until it is this copy's, for `shortcutFor`
        /// seconds at most (the stuck copy holds it until it ends, a few hundredths of a second after `ready`; the app's
        /// own retry every 2 s goes on after that).
        public static let shortcutPoll: TimeInterval = 0.05
        public static let shortcutFor: TimeInterval = 3
        /// Whether the stuck copy is still running is looked at every `stuckPoll` seconds, from the answer until it has
        /// ended; after `stuckLingers` seconds (it ends by `StallExit.hardCap`, so it should be gone long before), the app
        /// says so, and it is looked at every `stuckPollSlow` seconds from then on.
        public static let stuckPoll: TimeInterval = 0.05
        public static let stuckLingers: TimeInterval = 15
        public static let stuckPollSlow: TimeInterval = 1

        public enum State: Equatable { case waiting, confirming, ready, over }
        public private(set) var state = State.waiting
        /// Whether the stuck copy has ended (it had, when `onStuckGone` was called).
        public private(set) var stuckGone = false
        /// Reads of the window list so far (all rounds).
        public private(set) var reads = 0

        private let claim: Claim
        private let listed: () -> [UInt32]
        private let shown: () -> Bool
        private let flush: () -> Void
        private let after: (TimeInterval, @escaping () -> Void) -> Void
        private let now: () -> TimeInterval
        private let stuckAlive: () -> Bool
        private let quit: () -> Void
        private let onReady: (_ late: Bool, _ reads: Int) -> Void
        private let shortcut: () -> Bool
        private let onStuckGone: () -> Void
        private let onStuckLingers: () -> Void
        private let onGaveUp: () -> Void
        private var startedAt: TimeInterval = 0
        private var lastWhole: [UInt32] = []

        /// `listed`: the displays macOS lists as active. `shown`: whether the window server shows this copy's canvases
        /// over every listed display. `flush`: pushes what is drawn to the screen. `after`: runs a block later, on the
        /// main thread. `now`: seconds, any steady clock. `stuckAlive`: whether the stuck copy is still running. `quit`:
        /// the owner quit during the stall (it ends this copy). `onReady`: `ready` was written; `late` if the stuck copy
        /// had already ended (its covers came down before this copy's were up). `shortcut`: asks for ⌃⌥⌘Q again and says
        /// whether it is this copy's now. `onStuckGone`: the stuck copy has ended (once): until then every display stays
        /// covered whole, whatever is judged, since its covers may be in what is captured. `onStuckLingers`: it is still
        /// running `stuckLingers` after the answer (once). `onGaveUp`: no `ready` will be written (the canvases were never
        /// seen in time), so the stuck copy ends by its own wait, its covers coming down before these were seen.
        public init(claim: Claim, listed: @escaping () -> [UInt32], shown: @escaping () -> Bool, flush: @escaping () -> Void,
                    after: @escaping (TimeInterval, @escaping () -> Void) -> Void, now: @escaping () -> TimeInterval,
                    stuckAlive: @escaping () -> Bool, quit: @escaping () -> Void,
                    onReady: @escaping (_ late: Bool, _ reads: Int) -> Void, shortcut: @escaping () -> Bool = { true },
                    onStuckGone: @escaping () -> Void = {}, onStuckLingers: @escaping () -> Void = {},
                    onGaveUp: @escaping () -> Void = {}) {
            self.claim = claim; self.listed = listed; self.shown = shown; self.flush = flush; self.after = after
            self.now = now; self.stuckAlive = stuckAlive; self.quit = quit; self.onReady = onReady; self.shortcut = shortcut
            self.onStuckGone = onStuckGone; self.onStuckLingers = onStuckLingers; self.onGaveUp = onGaveUp
        }

        /// Right after the stuck copy's answer: from now until `ready` (or `watchFor`), a quit during the stall is looked for.
        public func start() {
            startedAt = now()
            watchQuit()
            watchStuck(lingersSaid: false)
        }

        /// The owner quit during the stall: this copy ends.
        private func stand() {
            state = .over
            quitSeen = true
            quit()
        }
        private var quitSeen = false

        /// Until the stuck copy has ended (also after giving up on `ready`: its end lets the covers be judged again).
        private func watchStuck(lingersSaid: Bool) {
            guard !quitSeen, !stuckGone else { return }
            if !stuckAlive() { stuckGone = true; onStuckGone(); return }
            var said = lingersSaid
            if !said, now() - startedAt >= Self.stuckLingers { said = true; onStuckLingers() }
            after(said ? Self.stuckPollSlow : Self.stuckPoll) { [weak self] in self?.watchStuck(lingersSaid: said) }
        }

        private func giveUp() {
            guard state != .over else { return }
            state = .over
            onGaveUp()
        }

        private var watching: Bool { state != .ready && state != .over && now() - startedAt < Self.watchFor }

        private func watchQuit() {
            guard watching else { if state != .ready { giveUp() }; return }
            if claim.quitAsked { stand(); return }
            after(Self.quitPoll) { [weak self] in self?.watchQuit() }
        }

        /// A drawing was handed to the screen: `whole`, the displays it covers whole. Once it covers every listed display
        /// whole, it is pushed to the screen and the window list is read until it shows the canvases; then `ready`.
        public func drawn(whole: [UInt32]) {
            lastWhole = whole
            guard state == .waiting, watching, Handover.coversEveryDisplay(whole: whole, listed: listed()) else { return }
            state = .confirming
            flush()
            confirm(round: 0)
        }

        private func confirm(round: Int) {
            after(Self.readyPoll) { [weak self] in
                guard let self, self.state == .confirming else { return }
                guard self.watching else { self.giveUp(); return }
                if self.claim.quitAsked { self.stand(); return }
                self.reads += 1
                guard self.shown() else {
                    // Not seen in this round: no `ready` (the stuck copy's own wait ends it, covers and all). Another round
                    // starts from the last drawing while there is time.
                    if round + 1 < Self.readyTries { self.confirm(round: round + 1); return }
                    self.state = .waiting
                    self.after(Self.readyPoll) { [weak self] in guard let self else { return }; self.drawn(whole: self.lastWhole) }
                    return
                }
                self.after(Self.readyAfter) { [weak self] in
                    guard let self, self.state == .confirming else { return }
                    if self.claim.quitAsked { self.stand(); return }
                    let late = !self.stuckAlive()
                    self.claim.ready()
                    self.state = .ready
                    self.onReady(late, self.reads)
                    self.askForShortcut(until: self.now() + Self.shortcutFor)
                }
            }
        }

        private func askForShortcut(until end: TimeInterval) {
            guard !shortcut(), now() < end else { return }
            after(Self.shortcutPoll) { [weak self] in self?.askForShortcut(until: end) }
        }
    }
}

extension Handover {
    /// One look at the stuck copy, as the app reads it (tests make it up).
    public struct StuckLook: Equatable, Sendable {
        /// What the kernel says of its pid: gone (ESRCH), known, or it would not say.
        public enum Kernel: Equatable, Sendable { case gone, known, unsure }
        public var kernel: Kernel
        /// Launch Services lists a running app with that pid.
        public var listed: Bool
        /// The bundle identifier Launch Services gives that pid (nil: none, or not known).
        public var bundleID: String?
        /// When the process with that pid started (nil: not known).
        public var startTime: Int64?
        /// The pids owning windows on screen now (nil: the window list could not be read).
        public var windowOwners: [Int32]?

        public init(kernel: Kernel, listed: Bool, bundleID: String?, startTime: Int64?, windowOwners: [Int32]?) {
            self.kernel = kernel; self.listed = listed; self.bundleID = bundleID; self.startTime = startTime
            self.windowOwners = windowOwners
        }
    }

    /// Whether the stuck copy (`pid`, started at `startedAt` when it was claimed, if known) may still have covers on
    /// screen. While any on-screen window is its pid's, or the window list cannot be read, yes: the window server takes
    /// a process's windows off some milliseconds after it ends. Otherwise gone only when the kernel no longer knows the
    /// pid, the pid's process started at another time, or Launch Services names another app's identifier for it; if
    /// the kernel will not say, as Launch Services lists it. Anything unclear counts as still there.
    public static func stuckCopyStillThere(_ pid: Int32, _ look: StuckLook, ownBundleID: String?, startedAt: Int64?) -> Bool {
        guard let owners = look.windowOwners, !owners.contains(pid) else { return true }
        switch look.kernel {
        case .gone: return false
        case .unsure: return look.listed
        case .known:
            if let was = startedAt, let now = look.startTime, now != was { return false }
            if let id = look.bundleID, let own = ownBundleID, id != own { return false }
            return true
        }
    }
}
