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

        public enum State: Equatable { case waiting, confirming, ready, over }
        public private(set) var state = State.waiting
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
        private var startedAt: TimeInterval = 0
        private var lastWhole: [UInt32] = []

        /// `listed`: the displays macOS lists as active. `shown`: whether the window server shows this copy's canvases
        /// over every listed display. `flush`: pushes what is drawn to the screen. `after`: runs a block later, on the
        /// main thread. `now`: seconds, any steady clock. `stuckAlive`: whether the stuck copy is still running. `quit`:
        /// the owner quit during the stall (it ends this copy). `onReady`: `ready` was written; `late` if the stuck copy
        /// had already ended (its covers came down before this copy's were up). `shortcut`: asks for ⌃⌥⌘Q again and says
        /// whether it is this copy's now.
        public init(claim: Claim, listed: @escaping () -> [UInt32], shown: @escaping () -> Bool, flush: @escaping () -> Void,
                    after: @escaping (TimeInterval, @escaping () -> Void) -> Void, now: @escaping () -> TimeInterval,
                    stuckAlive: @escaping () -> Bool, quit: @escaping () -> Void,
                    onReady: @escaping (_ late: Bool, _ reads: Int) -> Void, shortcut: @escaping () -> Bool = { true }) {
            self.claim = claim; self.listed = listed; self.shown = shown; self.flush = flush; self.after = after
            self.now = now; self.stuckAlive = stuckAlive; self.quit = quit; self.onReady = onReady; self.shortcut = shortcut
        }

        /// Right after the stuck copy's answer: from now until `ready` (or `watchFor`), a quit during the stall is looked for.
        public func start() {
            startedAt = now()
            watchQuit()
        }

        private var watching: Bool { state != .ready && state != .over && now() - startedAt < Self.watchFor }

        private func watchQuit() {
            guard watching else { if state != .ready { state = .over }; return }
            if claim.quitAsked { state = .over; quit(); return }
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
                guard self.watching else { self.state = .over; return }
                if self.claim.quitAsked { self.state = .over; self.quit(); return }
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
                    if self.claim.quitAsked { self.state = .over; self.quit(); return }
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
