// SPDX-License-Identifier: Apache-2.0
// The Testing edition's own names, in one place. They live in this module, which only the Testing app links, so they
// never reach the release app's binary. Everything else is in SafeSightMacCore's Identifiers.swift; a test keeps each
// value exactly as it was.

public enum TestingIdentifiers {
    /// The main-thread watchdog's queue label.
    public static let watchdogQueue = "safesightmac.testing.watchdog"
    /// The stall note: the time the watchdog ended the app, in the app's own folder.
    public static let stallNoteFile = "ended-itself.txt"
    /// The running note: "running <pid> <seconds since 1970>", written at launch and emptied when the app is quit, so the
    /// next launch can tell a run that ended without being quit.
    public static let runningFile = "running.txt"
    /// The handover file: how a stuck copy hands over to a new one (Handover).
    public static let handoverFile = "handover.txt"
    /// The restart ledger: this boot's starts again after a stall (Handover).
    public static let restartsFile = "restarts.txt"
    /// The queue that reads the quit key while the main thread is stuck (QuitKeyWatch).
    public static let quitKeyQueue = "safesightmac.testing.quitkey"
}
