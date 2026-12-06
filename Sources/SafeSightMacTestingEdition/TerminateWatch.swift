// SPDX-License-Identifier: Apache-2.0
// A terminate signal (SIGTERM, what `kill` sends by default), seen off the main thread, so it is seen during a stall too.
// Left to itself, SIGTERM ends the app at once; during a stall's handover that would leave the new copy to come back.
// Here it is taken on a queue of its own at launch, and the app's action ends it as at once, standing the handover down
// first. Made at launch; while nothing arrives it costs nothing (a kernel event source, no timer).
import Darwin
import Dispatch

public final class TerminateWatch: @unchecked Sendable {
    private let source: DispatchSourceSignal

    /// `action` runs on this watch's own queue, once a SIGTERM arrives; it must end the app.
    public init(action: @escaping @Sendable () -> Void) {
        let queue = DispatchQueue(label: "terminate-watch", qos: .userInteractive)
        source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler(handler: action)
        source.resume()
        // Only once the source is listening: from here a SIGTERM no longer ends the app by itself.
        _ = signal(SIGTERM, SIG_IGN)
    }

    deinit {
        _ = signal(SIGTERM, SIG_DFL)
        source.cancel()
    }
}
