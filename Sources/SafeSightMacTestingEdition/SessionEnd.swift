// SPDX-License-Identifier: Apache-2.0
// Whether the session is ending (log out, restart, shut down), read without the main thread: a stall then must not
// start the app again. loginwindow posts Darwin notifications when it begins one and when one is cancelled; the tokens
// are registered at launch and only checked (`notify_check`, no allocation) at the end. Nothing is posted.
import Darwin
import Foundation
import notify
import Synchronization

public final class SessionEnd: @unchecked Sendable {
    /// loginwindow's names (read from its binary on macOS 26).
    public static let endingNames = ["com.apple.system.loginwindow.logoutInitiated",
                                     "com.apple.system.loginwindow.shutdownInitiated",
                                     "com.apple.system.loginwindow.restartinitiated",
                                     "com.apple.system.loginwindow.logoutNoReturn",
                                     "com.apple.system.loginwindow.shutdownNoReturn"]
    public static let cancelledNames = ["com.apple.system.loginwindow.logoutcancelled"]

    private let ending: [Int32]
    private let cancelled: [Int32]
    private let latched = Atomic<Bool>(false)

    /// Main thread, at launch. Names are stand-ins in tests.
    public init(ending: [String] = SessionEnd.endingNames, cancelled: [String] = SessionEnd.cancelledNames) {
        func register(_ names: [String]) -> [Int32] {
            names.compactMap { name in
                var t: Int32 = 0
                return notify_register_check(name, &t) == UInt32(NOTIFY_STATUS_OK) ? t : nil
            }
        }
        self.ending = register(ending); self.cancelled = register(cancelled)
        _ = isEnding()          // the first check of a token always reports a change; take it now
        latched.store(false, ordering: .sequentiallyConsistent)
    }

    /// Whether the session has begun to end since launch (and was not cancelled since). Any thread. When both came
    /// between two checks, it counts as ending: a stall then is not started again.
    public func isEnding() -> Bool {
        func any(_ tokens: [Int32]) -> Bool {
            var hit = false
            for t in tokens { var c: Int32 = 0; if notify_check(t, &c) == UInt32(NOTIFY_STATUS_OK), c != 0 { hit = true } }
            return hit
        }
        let cancel = any(cancelled), end = any(ending)
        if end { latched.store(true, ordering: .sequentiallyConsistent) }
        else if cancel { latched.store(false, ordering: .sequentiallyConsistent) }
        return latched.load(ordering: .sequentiallyConsistent)
    }
}
