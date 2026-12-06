// SPDX-License-Identifier: Apache-2.0
// ⌃⌥⌘Q while the main thread is stuck. The shortcut's own handler runs on the main thread, so during a stall nothing
// hears it; and a stall must not lead to a new copy when its owner asked to quit. While the main thread has been silent
// for a second or more with a cover up, this reads the state of the Q key and the modifier keys on a thread of its own
// (`CGEventSource.keyState`, which reads whether a key is down now, not what was typed; no event is watched or kept),
// twenty times a second; when ⌃⌥⌘Q is down it ends the app for good. It never runs while the main thread answers, and
// it has its own queue, so a call that hangs (the window server stuck) never holds up the stall watchdog. Its timer is
// made at launch, suspended; during a stall it is only resumed and suspended, from the watchdog's thread.
//
// Not relied on: Apple's documentation of `keyState` says nothing about permissions, and whether it reports a key held
// down in a sandboxed app without Input Monitoring is not shown (it was not tried live). If it does not, ⌃⌥⌘Q pressed
// during a stall is not heard; the stall ends as any stall does (`StallExit.hardCap` at the latest), and the copy that
// takes over answers ⌃⌥⌘Q as soon as it registers the shortcut.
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
    private let timer: DispatchSourceTimer
    private let running = Atomic<Bool>(false)
    private let fired = Atomic<Bool>(false)

    /// Whether ⌃⌥⌘Q is down now, for the Q key at `key` (Shift may be down too; nothing else matters).
    public static let keysDown: @Sendable (UInt16) -> Bool = { key in
        let f = CGEventSource.flagsState(.combinedSessionState)
        return f.contains([.maskControl, .maskAlternate, .maskCommand]) && CGEventSource.keyState(.combinedSessionState, key: key)
    }

    /// `action` ends the app for good; it runs once, on this watch's queue. At launch: the timer is made here, suspended.
    public init(pressed: @escaping @Sendable (UInt16) -> Bool = QuitKeyWatch.keysDown, action: @escaping @Sendable () -> Void) {
        self.pressed = pressed
        self.action = action
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.look() }
    }

    deinit {
        if !running.load(ordering: .sequentiallyConsistent) { timer.resume() }      // a suspended source must not be freed
        timer.cancel()
    }

    /// From the stall watchdog's checks, on its thread only: watching while the main thread is silent (with a cover up),
    /// not otherwise. Only resumes or suspends the timer made at launch: nothing is made.
    public func mainThreadSilent(_ silent: Bool) {
        guard running.load(ordering: .sequentiallyConsistent) != silent else { return }
        running.store(silent, ordering: .sequentiallyConsistent)
        if silent { timer.resume() } else { timer.suspend() }
    }

    public var watching: Bool { running.load(ordering: .sequentiallyConsistent) }

    /// One look. Returns true when it ended the app (in tests, when `action` ran).
    @discardableResult
    func look() -> Bool {
        guard pressed(qKey.load(ordering: .relaxed)), !fired.exchange(true, ordering: .sequentiallyConsistent) else { return false }
        action()
        return true
    }
}
