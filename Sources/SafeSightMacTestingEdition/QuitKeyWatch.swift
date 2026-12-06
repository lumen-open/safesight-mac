// SPDX-License-Identifier: Apache-2.0
// ⌃⌥⌘Q while the main thread is stuck. The shortcut's own handler runs on the main thread, so during a stall nothing
// hears it; and a stall must not lead to a new copy when its owner asked to quit. While the main thread has been silent
// for a second or more with a cover up, this reads the state of the Q key and the modifier keys on a thread of its own
// (`CGEventSource.keyState`, which reads whether a key is down now, not what was typed; no event is watched or kept),
// twenty times a second; when ⌃⌥⌘Q is down it ends the app for good. It never runs while the main thread answers, and
// it has its own queue, so a call that hangs (the window server stuck) never holds up the stall watchdog.
import CoreGraphics
import Foundation
import Synchronization

public final class QuitKeyWatch: @unchecked Sendable {
    public static let interval: TimeInterval = 0.05
    /// The Q key's code in the layout in use (it moves with the layout: AZERTY, Dvorak). Set from the main thread when the
    /// layout changes; read here.
    public let qKey = Atomic<UInt16>(12)
    private let pressed: @Sendable (UInt16) -> Bool
    private let action: @Sendable () -> Void
    private let queue = DispatchQueue(label: TestingIdentifiers.quitKeyQueue, qos: .userInteractive)
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private let fired = Atomic<Bool>(false)

    /// Whether ⌃⌥⌘Q is down now, for the Q key at `key` (Shift may be down too; nothing else matters).
    public static let keysDown: @Sendable (UInt16) -> Bool = { key in
        let f = CGEventSource.flagsState(.combinedSessionState)
        return f.contains([.maskControl, .maskAlternate, .maskCommand]) && CGEventSource.keyState(.combinedSessionState, key: key)
    }

    /// `action` ends the app for good; it runs once, on this watch's queue.
    public init(pressed: @escaping @Sendable (UInt16) -> Bool = QuitKeyWatch.keysDown, action: @escaping @Sendable () -> Void) {
        self.pressed = pressed
        self.action = action
    }

    /// From the stall watchdog's checks: watching while the main thread is silent (with a cover up), not otherwise.
    public func mainThreadSilent(_ silent: Bool) {
        lock.withLock {
            if silent, timer == nil {
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(10))
                t.setEventHandler { [weak self] in self?.look() }
                t.resume()
                timer = t
            } else if !silent, let t = timer {
                t.cancel(); timer = nil
            }
        }
    }

    public var watching: Bool { lock.withLock { timer != nil } }

    /// One look. Returns true when it ended the app (in tests, when `action` ran).
    @discardableResult
    func look() -> Bool {
        guard pressed(qKey.load(ordering: .relaxed)), !fired.exchange(true, ordering: .sequentiallyConsistent) else { return false }
        action()
        return true
    }
}
